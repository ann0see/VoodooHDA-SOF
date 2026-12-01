// SPDX-License-Identifier: BSD-3-Clause
/*
 * VoodooHDASofEngine — see VoodooHDASofEngine.h.
 */

#include "VoodooHDASofEngine.h"
#include "VoodooHDASof.h"

#include <IOKit/IOLib.h>
#include <IOKit/IOWorkLoop.h>
#include <IOKit/audio/IOAudioStream.h>
#include <IOKit/audio/IOAudioTypes.h>
#include <IOKit/audio/IOAudioDefines.h>
#include <IOKit/audio/IOAudioLevelControl.h>
#include <IOKit/audio/IOAudioToggleControl.h>

#include "rnnoise/rnnoise_kern.h"
#include "rnnoise/rnn_kern.h"

/* device names; SOF_LANG=tr at build time gives the Turkish ones */
#if SOF_LANG_TR
#define SOF_NAME_MIC		"Dahili Mikrofon"
#define SOF_NAME_MIC_NR		"Dahili Mikrofon (G\xc3\xbcr\xc3\xbclt\xc3\xbc Azaltma)"
#else
#define SOF_NAME_MIC		"Internal Microphone"
#define SOF_NAME_MIC_NR		"Internal Microphone (Noise Reduction)"
#endif

#define ENGLOG(fmt, ...)	IOLog("VoodooHDA SOF engine: " fmt "\n", ##__VA_ARGS__)

#define super IOAudioEngine
OSDefineMetaClassAndStructors(VoodooHDASofEngine, IOAudioEngine)

/* RNNoise band gain floor per strength %: 10^(-0.02 * pct), 100 % = 0 (no floor); no libm in the kernel */
static const float kSofNrFloor[SOF_NR_STRENGTH_MAX + 1] = {
	1.000000e+00f, 9.549926e-01f, 9.120108e-01f, 8.709636e-01f, 8.317638e-01f, 7.943282e-01f,
	7.585776e-01f, 7.244360e-01f, 6.918310e-01f, 6.606934e-01f, 6.309573e-01f, 6.025596e-01f,
	5.754399e-01f, 5.495409e-01f, 5.248075e-01f, 5.011872e-01f, 4.786301e-01f, 4.570882e-01f,
	4.365158e-01f, 4.168694e-01f, 3.981072e-01f, 3.801894e-01f, 3.630781e-01f, 3.467369e-01f,
	3.311311e-01f, 3.162278e-01f, 3.019952e-01f, 2.884032e-01f, 2.754229e-01f, 2.630268e-01f,
	2.511886e-01f, 2.398833e-01f, 2.290868e-01f, 2.187762e-01f, 2.089296e-01f, 1.995262e-01f,
	1.905461e-01f, 1.819701e-01f, 1.737801e-01f, 1.659587e-01f, 1.584893e-01f, 1.513561e-01f,
	1.445440e-01f, 1.380384e-01f, 1.318257e-01f, 1.258925e-01f, 1.202264e-01f, 1.148154e-01f,
	1.096478e-01f, 1.047129e-01f, 1.000000e-01f, 9.549926e-02f, 9.120108e-02f, 8.709636e-02f,
	8.317638e-02f, 7.943282e-02f, 7.585776e-02f, 7.244360e-02f, 6.918310e-02f, 6.606934e-02f,
	6.309573e-02f, 6.025596e-02f, 5.754399e-02f, 5.495409e-02f, 5.248075e-02f, 5.011872e-02f,
	4.786301e-02f, 4.570882e-02f, 4.365158e-02f, 4.168694e-02f, 3.981072e-02f, 3.801894e-02f,
	3.630781e-02f, 3.467369e-02f, 3.311311e-02f, 3.162278e-02f, 3.019952e-02f, 2.884032e-02f,
	2.754229e-02f, 2.630268e-02f, 2.511886e-02f, 2.398833e-02f, 2.290868e-02f, 2.187762e-02f,
	2.089296e-02f, 1.995262e-02f, 1.905461e-02f, 1.819701e-02f, 1.737801e-02f, 1.659587e-02f,
	1.584893e-02f, 1.513561e-02f, 1.445440e-02f, 1.380384e-02f, 1.318257e-02f, 1.258925e-02f,
	1.202264e-02f, 1.148154e-02f, 1.096478e-02f, 1.047129e-02f, 0.000000e+00f
};

bool VoodooHDASofEngine::initWithSof(VoodooHDASof *sof, UInt32 nrMode)
{
	if (!super::init(NULL) || !sof || !sof->captureBuffer() || nrMode > kSofNrStrong)
		return false;
	mSof = sof;
	mSof->retain();
	mNrMode = nrMode;
	if (mNrMode == kSofNrOff)
		return true;
	/* RNNoise is a single static instance: only one noise-reduced engine may exist */
	mNrLock = IOLockAlloc();
	mNrIn = (float *)IOMalloc(RNNK_FRAME * sizeof(float));
	mNrBlk = (float *)IOMalloc(RNNK_FRAME * sizeof(float));
	mNrOut = (float *)IOMalloc(SOF_RING_FRAMES * sizeof(float));
	if (!mNrLock || !mNrIn || !mNrBlk || !mNrOut)
		return false;
	mNrStrength = mNrStrengthApplied = mNrMode == kSofNrStrong ? SOF_NR_STRENGTH_MAX : SOF_NR_STRENGTH_LIGHT;
	if (rnnk_init(kSofNrFloor[mNrStrengthApplied]) != 0) {
		ENGLOG("error: RNNoise init failed");
		return false;
	}
	setProperty(SOF_NR_STRENGTH_KEY, mNrStrength, 32);
	mGate = mGateApplied = 0;
	mGateGain = 1.0f;
	mSpeechDb = -99.0f;
	setProperty(SOF_GATE_KEY, (unsigned long long)0, 32);
	setProperty(SOF_LEVEL_KEY, (unsigned long long)0, 32);
	return true;
}

void VoodooHDASofEngine::free()
{
	if (mPosTimer) {
		mPosTimer->release();
		mPosTimer = NULL;
	}
	if (mSof) {
		mSof->release();
		mSof = NULL;
	}
	if (mNrIn)
		IOFree(mNrIn, RNNK_FRAME * sizeof(float));
	if (mNrBlk)
		IOFree(mNrBlk, RNNK_FRAME * sizeof(float));
	if (mNrOut)
		IOFree(mNrOut, SOF_RING_FRAMES * sizeof(float));
	mNrIn = mNrBlk = mNrOut = NULL;
	if (mNrLock) {
		IOLockFree(mNrLock);
		mNrLock = NULL;
	}
	super::free();
}

bool VoodooHDASofEngine::initHardware(IOService *provider)
{
	IOAudioSampleRate rate = { SOF_DMIC_RATE, 0 };
	IOAudioStreamFormat format = {
		SOF_DMIC_CHANNELS,				/* channels */
		kIOAudioStreamSampleFormatLinearPCM,
		kIOAudioStreamNumericRepresentationSignedInt,
		16,						/* bit depth */
		16,						/* bit width */
		kIOAudioStreamAlignmentLowByte,
		kIOAudioStreamByteOrderLittleEndian,
		true,						/* mixable */
		0
	};
	IOAudioStreamFormatExtension formatEx = {
		kFormatExtensionCurrentVersion, 0, 1, SOF_DMIC_FRAME_BYTES
	};
	IOAudioStream *stream;

	if (!super::initHardware(provider))
		return false;

	setDescription(mNrMode == kSofNrOff ? SOF_NAME_MIC : SOF_NAME_MIC_NR);
	setSampleRate(&rate);
	setNumSampleFramesPerBuffer(SOF_DMIC_BUF_SIZE / SOF_DMIC_FRAME_BYTES);
	setInputSampleOffset(SOF_ENGINE_INPUT_OFFSET);
	setSampleLatency(SOF_ENGINE_INPUT_OFFSET);
	setClockIsStable(true);

	stream = new IOAudioStream;
	if (!stream || !stream->initWithAudioEngine(this, kIOAudioStreamDirectionInput, 1)) {
		ENGLOG("error: IOAudioStream init failed");
		if (stream)
			stream->release();
		return false;
	}
	stream->setSampleBuffer(mSof->captureBuffer(), SOF_DMIC_BUF_SIZE);
	stream->addAvailableFormat(&format, &formatEx, &rate, &rate);
	addAudioStream(stream);
	stream->setFormat(&format, &formatEx);
	stream->setTerminalType(INPUT_MICROPHONE);
	stream->release();

	if (!createControls())
		ENGLOG("warning: no input level controls");

	mPosTimer = IOTimerEventSource::timerEventSource(this, &VoodooHDASofEngine::posTimerFired);
	if (!mPosTimer || !getWorkLoop() || getWorkLoop()->addEventSource(mPosTimer) != kIOReturnSuccess) {
		ENGLOG("error: no position timer");
		return false;
	}
	ENGLOG("ready: 48 kHz, 2 ch, S16LE, %u frames%s", (unsigned)(SOF_DMIC_BUF_SIZE / SOF_DMIC_FRAME_BYTES),
	       mNrMode == kSofNrOff ? "" : ", noise reduction");
	if (mNrMode != kSofNrOff)
		ENGLOG("noise reduction strength %u %% (default)", (unsigned)mNrStrength);
	return true;
}

/*
 * Noise reduction strength from user space (SofMicBar):
 * IORegistryEntrySetCFProperties(engine, { "SofNrStrength" = 0..100 }).
 * Only stored here; convertInputSamples hands the new floor to RNNoise under mNrLock.
 */
IOReturn VoodooHDASofEngine::setProperties(OSObject *properties)
{
	OSDictionary *dict = OSDynamicCast(OSDictionary, properties);
	OSNumber *num;
	UInt32 pct;

	if (!dict)
		return kIOReturnUnsupported;
	/* fault injection for testing the watchdog (sofctl test stall|ipc); only with -voodoosofdbg */
	OSString *fault = OSDynamicCast(OSString, dict->getObject("SofTestFault"));
	if (fault)
		return mSof->testFault(fault->getCStringNoCopy()) ? kIOReturnSuccess : kIOReturnNotPermitted;
	if (mNrMode == kSofNrOff)
		return kIOReturnUnsupported;
	num = OSDynamicCast(OSNumber, dict->getObject(SOF_GATE_KEY));
	if (num) {
		UInt32 g = num->unsigned32BitValue();
		if (g != 0 && (g < SOF_GATE_MIN || g > SOF_GATE_MAX))
			return kIOReturnBadArgument;
		if (g != mGate) {
			if (g)
				ENGLOG("near-voice gate on: threshold -%u dBFS", (unsigned)g);
			else
				ENGLOG("near-voice gate off");
		}
		mGate = g;
		setProperty(SOF_GATE_KEY, g, 32);
		if (!dict->getObject(SOF_NR_STRENGTH_KEY))
			return kIOReturnSuccess;
	}
	num = OSDynamicCast(OSNumber, dict->getObject(SOF_NR_STRENGTH_KEY));
	if (!num)
		return kIOReturnUnsupported;
	pct = num->unsigned32BitValue();
	if (pct > SOF_NR_STRENGTH_MAX)
		return kIOReturnBadArgument;
	if (pct != mNrStrength)
		ENGLOG("noise reduction strength %u %%", (unsigned)pct);
	mNrStrength = pct;
	setProperty(SOF_NR_STRENGTH_KEY, pct, 32);
	return kIOReturnSuccess;
}

/* "Input level" slider (-50..+20 dB, 1 dB steps, bottom = mute) and input mute, both channels together */
bool VoodooHDASofEngine::createControls()
{
	IOAudioControl *vol, *mute;

	vol = IOAudioLevelControl::createVolumeControl(SOF_VOL_DEFAULT, 0, SOF_VOL_STEPS,
			(IOFixed)(SOF_VOL_MIN_DB * 65536), (IOFixed)(SOF_VOL_MAX_DB * 65536),
			kIOAudioControlChannelIDAll, kIOAudioControlChannelNameAll, 0, kIOAudioControlUsageInput);
	if (!vol)
		return false;
	vol->setValueChangeHandler(&VoodooHDASofEngine::volumeChanged, this);
	addDefaultAudioControl(vol);
	mVolCtl = vol;
	vol->release();

	mute = IOAudioToggleControl::createMuteControl(false, kIOAudioControlChannelIDAll,
			kIOAudioControlChannelNameAll, 0, kIOAudioControlUsageInput);
	if (!mute)
		return false;
	mute->setValueChangeHandler(&VoodooHDASofEngine::muteChanged, this);
	addDefaultAudioControl(mute);
	mMuteCtl = mute;
	mute->release();
	return true;
}

/* mirror a DSP-wide setting into the other engine's control (no handler call) */
static void syncPeerControl(IOAudioControl *ctl, SInt32 value)
{
	OSNumber *n;

	if (!ctl || !(n = OSNumber::withNumber((unsigned long long)(UInt32)value, 32)))
		return;
	ctl->hardwareValueChanged(n);
	n->release();
}

IOReturn VoodooHDASofEngine::volumeChanged(OSObject *target, IOAudioControl *, SInt32 oldValue, SInt32 newValue)
{
	VoodooHDASofEngine *self = OSDynamicCast(VoodooHDASofEngine, target);

	if (!self || newValue < 0)
		return kIOReturnBadArgument;
	ENGLOG("input level %d -> %d (%d dB)", (int)oldValue, (int)newValue, (int)newValue + SOF_VOL_MIN_DB);
	if (!self->mSof->setCaptureVolume((UInt32)newValue))
		return kIOReturnError;
	if (self->mPeer)
		syncPeerControl(self->mPeer->mVolCtl, newValue);
	return kIOReturnSuccess;
}

IOReturn VoodooHDASofEngine::muteChanged(OSObject *target, IOAudioControl *, SInt32 oldValue, SInt32 newValue)
{
	VoodooHDASofEngine *self = OSDynamicCast(VoodooHDASofEngine, target);

	if (!self)
		return kIOReturnBadArgument;
	ENGLOG("input mute %s", newValue ? "on" : "off");
	if (!self->mSof->setCaptureMute(newValue != 0))
		return kIOReturnError;
	if (self->mPeer)
		syncPeerControl(self->mPeer->mMuteCtl, newValue);
	return kIOReturnSuccess;
}

void VoodooHDASofEngine::stop(IOService *provider)
{
	if (mPeer) {
		mPeer->mPeer = NULL;
		mPeer = NULL;
	}
	if (mPosTimer) {
		mPosTimer->cancelTimeout();
		if (getWorkLoop())
			getWorkLoop()->removeEventSource(mPosTimer);
	}
	if (mRunning) {
		mRunning = false;
		mSof->captureStop();
	}
	super::stop(provider);
}

IOReturn VoodooHDASofEngine::performAudioEngineStart()
{
	if (!mSof->captureStart()) {
		ENGLOG("error: capture start failed");
		return kIOReturnError;
	}
	mWraps = 0;
	if (mNrLock) {
		IOLockLock(mNrLock);
		mNrSync = false;
		mNrBlocks = 0;
		mLimHits = 0;
		mGateCut = 0;
		mNrSkips = mNrBehind = mNrMaxGap = 0;
		IOLockUnlock(mNrLock);
	}
	/*
	 * The other engine may already be running the shared stream, so the ring is not
	 * necessarily at frame 0: back-date the start time stamp to the ring's frame 0.
	 */
	uint64_t now, back, ts;
	UInt32 frame = mSof->captureFrame();
	clock_get_uptime(&now);
	nanoseconds_to_absolutetime((uint64_t)frame * 1000000000ULL / SOF_DMIC_RATE, &back);
	ts = now - back;
	mLastBytes = mSof->captureBytes();
	mGen = mSof->captureGeneration();
	mMovedAt = now;
	mStallReported = false;
	mRunning = true;
	takeTimeStamp(false, reinterpret_cast<AbsoluteTime *>(&ts));
	if (mPosTimer)
		mPosTimer->setTimeoutMS(SOF_ENGINE_POLL_MS);
	ENGLOG("started at ring frame %u", (unsigned)frame);
	return kIOReturnSuccess;
}

IOReturn VoodooHDASofEngine::performAudioEngineStop()
{
	if (mPosTimer)
		mPosTimer->cancelTimeout();
	if (mRunning) {
		mRunning = false;
		mSof->captureStop();
	}
	if (mNrLock)
		ENGLOG("stopped after %u buffer wraps (%u denoised blocks, %u limiter hits, %u gated, %u skips, "
		       "%u re-reads, max gap %u)", (unsigned)mWraps, (unsigned)mNrBlocks, (unsigned)mLimHits,
		       (unsigned)mGateCut, (unsigned)mNrSkips, (unsigned)mNrBehind, (unsigned)mNrMaxGap);
	else
		ENGLOG("stopped after %u buffer wraps", (unsigned)mWraps);
	return kIOReturnSuccess;
}

UInt32 VoodooHDASofEngine::getCurrentSampleFrame()
{
	return mSof->captureFrame();
}

IOReturn VoodooHDASofEngine::performFormatChange(IOAudioStream *, const IOAudioStreamFormat *newFormat,
		const IOAudioSampleRate *newSampleRate)
{
	/* single fixed format */
	if (newSampleRate && newSampleRate->whole != SOF_DMIC_RATE)
		return kIOReturnUnsupported;
	if (newFormat && (newFormat->fNumChannels != SOF_DMIC_CHANNELS || newFormat->fBitWidth != 16))
		return kIOReturnUnsupported;
	return kIOReturnSuccess;
}

/*
 * Feed the denoiser with the ring frames [mNrInPos, endFrame). Input block [s, s+480) comes out
 * (RNNoise adds one frame of delay) at ring positions [s+480, s+960): every output frame then
 * only depends on input that is older than itself, which the HAL never reads ahead of.
 * Latency: +20 ms. Caller holds mNrLock.
 */
/* Caller holds mNrLock. Fresh start: output ring, filters, limiter and RNNoise state are cleared. */
void VoodooHDASofEngine::nrReset()
{
	bzero(mNrOut, SOF_RING_FRAMES * sizeof(float));
	mNrFill = 0;
	mHpX1 = mHpX2 = mHpY1 = mHpY2 = 0;
	mLimGain = 1.0f;
	mGateGain = 1.0f;
	mGateHold = 0;
	rnnk_reset();
	mNrSync = true;
}

/*
 * Near-voice gate on one RNNoise output block (mNrBlk), and the speech level meter.
 * Block RMS at or above the threshold (or within the hold time after it) passes at unity;
 * below it the block is turned down 1:3 (gain = (rms / thr)^2, at most -30 dB). The gain ramps
 * across the block; opening is immediate, closing at most -1.4 dB per block. Caller holds mNrLock.
 */
void VoodooHDASofEngine::nrGate(float vad)
{
	double e = 0;
	for (UInt32 i = 0; i < RNNK_FRAME; i++)
		e += (double)mNrBlk[i] * mNrBlk[i];
	float rms = (float)rnnk_sqrt(e / RNNK_FRAME);

	/* meter: peak of the speech blocks, falling slowly */
	float lvl = mSpeechDb - SOF_LEVEL_DECAY;
	if (vad >= SOF_LEVEL_VAD && rms >= 1.0f) {
		float db = (float)(20.0 * rnnk_log10(rms / 32768.0));
		if (db > lvl)
			lvl = db;
	}
	mSpeechDb = lvl < -99.0f ? -99.0f : lvl;

	UInt32 want = mGate;
	if (want != mGateApplied) {
		float thr = 0;
		if (want >= SOF_GATE_MIN && want <= SOF_GATE_MAX) {
			thr = 32768.0f;
			for (UInt32 d = 0; d < want; d++)
				thr *= 0.891250938f;		/* -1 dB */
		}
		mGateThr = thr;
		mGateApplied = want;
		mGateHold = 0;
	}

	float target = 1.0f;
	if (mGateThr > 0) {
		if (rms >= mGateThr) {
			mGateHold = SOF_GATE_HOLD_BLOCKS;
		} else if (mGateHold) {
			mGateHold--;
		} else {
			float r = rms / mGateThr;
			target = r * r;
			if (target < SOF_GATE_FLOOR)
				target = SOF_GATE_FLOOR;
		}
		if (target < mGateGain * SOF_GATE_FALL)
			target = mGateGain * SOF_GATE_FALL;
		if (target < 0.5f)
			mGateCut++;
	}
	if (target == 1.0f && mGateGain == 1.0f)
		return;
	float g = mGateGain, step = (target - g) / RNNK_FRAME;
	for (UInt32 i = 0; i < RNNK_FRAME; i++) {
		g += step;
		mNrBlk[i] *= g;
	}
	mGateGain = target;
}

void VoodooHDASofEngine::nrFeed(const SInt16 *ring, UInt32 endFrame)
{
	/* 2nd-order Butterworth high-pass, fc 90 Hz, fs 48 kHz (RBJ cookbook) */
	const double b0 = 0.991704195577, b1 = -1.983408391154, b2 = 0.991704195577;
	const double a1 = -1.983339569599, a2 = 0.983477212710;

	UInt32 todo = (endFrame + SOF_RING_FRAMES - mNrInPos) % SOF_RING_FRAMES;

	while (todo--) {
		const SInt16 *f = ring + mNrInPos * SOF_DMIC_CHANNELS;
		if (mNrFill == 0)
			mNrBlockStart = mNrInPos;
		double x = 0.5 * ((double)f[0] + (double)f[1]);		/* RNNoise works in 16-bit scale */
		double y = b0 * x + b1 * mHpX1 + b2 * mHpX2 - a1 * mHpY1 - a2 * mHpY2;
		mHpX2 = mHpX1; mHpX1 = x;
		mHpY2 = mHpY1; mHpY1 = y;
		mNrIn[mNrFill++] = (float)y;
		mNrInPos = (mNrInPos + 1) % SOF_RING_FRAMES;
		if (mNrFill == RNNK_FRAME) {
			nrGate(rnnk_process(mNrBlk, mNrIn));
			UInt32 o = (mNrBlockStart + RNNK_FRAME) % SOF_RING_FRAMES;
			for (UInt32 i = 0; i < RNNK_FRAME; i++) {
				/* peak limiter: instant attack, 100 ms release */
				float v = mNrBlk[i], a = v < 0 ? -v : v;
				if (a * mLimGain > SOF_NR_LIMIT) {
					mLimGain = SOF_NR_LIMIT / a;
					mLimHits++;
				} else {
					mLimGain += (1.0f - mLimGain) * SOF_NR_LIMIT_RELEASE;
				}
				mNrOut[(o + i) % SOF_RING_FRAMES] = v * mLimGain;
			}
			mNrFill = 0;
			mNrBlocks++;
		}
	}
}

IOReturn VoodooHDASofEngine::convertInputSamples(const void *sampleBuf, void *destBuf, UInt32 firstSampleFrame,
		UInt32 numSampleFrames, const IOAudioStreamFormat *, IOAudioStream *)
{
	const SInt16 *src = (const SInt16 *)sampleBuf + firstSampleFrame * SOF_DMIC_CHANNELS;
	float *dst = (float *)destBuf;
	UInt32 n = numSampleFrames * SOF_DMIC_CHANNELS;
	const float scale = 1.0f / 32768.0f;

	/* IOAudioFamily never asks across the buffer end; if it ever did, give silence, not foreign memory */
	if (firstSampleFrame >= SOF_RING_FRAMES || numSampleFrames > SOF_RING_FRAMES - firstSampleFrame) {
		bzero(dst, n * sizeof(float));
		return kIOReturnSuccess;
	}
	if (mNrMode == kSofNrOff || !mNrLock) {
		for (UInt32 i = 0; i < n; i++)
			dst[i] = (float)src[i] * scale;
		return kIOReturnSuccess;
	}
	/* a long read goes through the denoiser in pieces, each judged like a normal read */
	for (UInt32 off = 0; off < numSampleFrames; off += SOF_NR_CHUNK) {
		UInt32 c = numSampleFrames - off < SOF_NR_CHUNK ? numSampleFrames - off : SOF_NR_CHUNK;
		nrConvert(sampleBuf, dst + off * SOF_DMIC_CHANNELS, firstSampleFrame + off, c);
	}
	return kIOReturnSuccess;
}

/* noise-reduced conversion of one read of at most SOF_NR_CHUNK frames, no wrap inside */
void VoodooHDASofEngine::nrConvert(const void *sampleBuf, float *dst, UInt32 firstSampleFrame, UInt32 numSampleFrames)
{
	const float scale = 1.0f / 32768.0f;

	IOLockLock(mNrLock);
	UInt32 gen = mSof->captureGeneration();
	if (gen != mNrGen) {		/* the stream was (re)started: old ring positions mean nothing now */
		mNrGen = gen;
		mNrSync = false;
	}
	UInt32 want = mNrStrength;
	if (want != mNrStrengthApplied && want <= SOF_NR_STRENGTH_MAX) {
		rnnk_set_floor(kSofNrFloor[want]);
		mNrStrengthApplied = want;
	}
	/*
	 * The HAL does not always read in one monotonic sequence: IO contexts restart, cycles get
	 * skipped after an overload, and reads can overlap. Judge every read against the DMA write
	 * position: older than what was fed -> already denoised, just copy; a small step ahead ->
	 * denoise up to it; a big jump or input the DMA may have overwritten -> skip ahead, keeping the
	 * denoiser state and feeding a short pre-roll so [first, end) is valid at once (no reset).
	 */
	UInt32 end = (firstSampleFrame + numSampleFrames) % SOF_RING_FRAMES;
	UInt32 w = mSof->captureFrame();
	UInt32 ageIn = (w + SOF_RING_FRAMES - mNrInPos) % SOF_RING_FRAMES;
	UInt32 ageEnd = (w + SOF_RING_FRAMES - end) % SOF_RING_FRAMES;
	UInt32 restart = (firstSampleFrame + SOF_RING_FRAMES - SOF_NR_PREROLL) % SOF_RING_FRAMES;
	if (!mNrSync) {
		nrReset();
		mNrInPos = restart;
	} else if (ageEnd >= ageIn) {
		mNrBehind++;			/* nothing new to feed */
	} else if (ageIn > SOF_NR_MAX_AGE || ageIn - ageEnd > SOF_NR_MAX_FEED) {
		if (++mNrSkips <= 5)			/* rare; first few are worth a line */
			ENGLOG("noise reduction: read jumped %u frames ahead (fed %u frames old), skipping ahead",
			       (unsigned)(ageIn - ageEnd), (unsigned)ageIn);
		mNrFill = 0;
		mNrInPos = restart;
	} else if (ageIn - ageEnd > mNrMaxGap) {
		mNrMaxGap = ageIn - ageEnd;
	}
	if (ageEnd < ageIn || !mNrSync || mNrInPos == restart)
		nrFeed((const SInt16 *)sampleBuf, end);
	mNrSync = true;
	for (UInt32 i = 0; i < numSampleFrames; i++) {
		float v = mNrOut[(firstSampleFrame + i) % SOF_RING_FRAMES] * scale;
		dst[2 * i] = v;
		dst[2 * i + 1] = v;
	}
	IOLockUnlock(mNrLock);
}

/*
 * No interrupts: poll the DMA position and take one time stamp per buffer wrap, back-dated by the
 * frames written since that wrap. The linear position counts every wrap, so a late poll (system
 * stalled longer than one buffer, 341 ms) still accounts for all of them instead of losing one.
 */
void VoodooHDASofEngine::pollPosition()
{
	UInt32 gen = mSof->captureGeneration();
	UInt32 bytes = mSof->captureBytes();
	UInt32 delta = bytes - mLastBytes;			/* mod 2^32, fine across the 4 GB wrap */
	UInt32 wraps;
	uint64_t now;

	clock_get_uptime(&now);
	if (gen != mGen) {
		/*
		 * The watchdog restarted the stream: the ring starts again at frame 0. Re-anchor with a
		 * new loop (forward jump; the HAL copes with that better than with time going back).
		 */
		uint64_t back, ts;
		UInt32 frame = (bytes % SOF_DMIC_BUF_SIZE) / SOF_DMIC_FRAME_BYTES;
		nanoseconds_to_absolutetime((uint64_t)frame * 1000000000ULL / SOF_DMIC_RATE, &back);
		ts = now - back;
		takeTimeStamp(true, reinterpret_cast<AbsoluteTime *>(&ts));
		mWraps++;
		ENGLOG("capture stream was restarted, time stamps re-anchored");
		mGen = gen;
		mLastBytes = bytes;
		mMovedAt = now;
		mStallReported = false;
		return;
	}
	/* frozen position while running: tell the SOF core once (it rate-limits the restarts) */
	if (bytes != mLastBytes) {
		mMovedAt = now;
		mStallReported = false;
	} else if (!mStallReported) {
		uint64_t ns;
		absolutetime_to_nanoseconds(now - mMovedAt, &ns);
		if (ns > (uint64_t)SOF_STALL_MS * 1000000ULL) {
			ENGLOG("capture position frozen for %llu ms", (unsigned long long)(ns / 1000000ULL));
			mStallReported = true;
			mSof->captureStalled();
		}
	}

	/* position jumped (stopped under us, back at 0): resync, no time stamps */
	if (delta > SOF_POLL_MAX_WRAPS * SOF_DMIC_BUF_SIZE) {
		mLastBytes = bytes;
		return;
	}
	wraps = (UInt32)(((uint64_t)(mLastBytes % SOF_DMIC_BUF_SIZE) + delta) / SOF_DMIC_BUF_SIZE);
	if (wraps) {
		uint64_t back, ts;
		UInt32 frame = (bytes % SOF_DMIC_BUF_SIZE) / SOF_DMIC_FRAME_BYTES;
		if (wraps > 1)
			ENGLOG("position poll was late: %u buffer wraps at once", (unsigned)wraps);
		for (UInt32 k = wraps; k > 0; k--) {		/* oldest wrap first */
			uint64_t frames = frame + (uint64_t)(k - 1) * SOF_RING_FRAMES;
			nanoseconds_to_absolutetime(frames * 1000000000ULL / SOF_DMIC_RATE, &back);
			ts = now - back;
			takeTimeStamp(true, reinterpret_cast<AbsoluteTime *>(&ts));
			mWraps++;
		}
	}
	mLastBytes = bytes;

	/* speech level for SofMicBar's gate setting (NR engine only) */
	if (mNrLock && ++mLevelPolls >= SOF_LEVEL_PUBLISH_POLLS) {
		mLevelPolls = 0;
		float db = mSpeechDb;
		UInt32 m = db <= -99.0f ? 0 : (UInt32)(-db + 0.5f);
		if (m != mLevelPublished) {
			mLevelPublished = m;
			setProperty(SOF_LEVEL_KEY, m, 32);
		}
	}
}

void VoodooHDASofEngine::posTimerFired(OSObject *owner, IOTimerEventSource *sender)
{
	VoodooHDASofEngine *self = OSDynamicCast(VoodooHDASofEngine, owner);

	if (!self || !self->mRunning)
		return;
	self->pollPosition();
	sender->setTimeoutMS(SOF_ENGINE_POLL_MS);
}
