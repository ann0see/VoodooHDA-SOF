// SPDX-License-Identifier: BSD-3-Clause
/*
 * VoodooHDASofEngine — IOAudioEngine for the Intel SOF DSP digital microphones
 * ("Internal Microphone"). Capture only, 48 kHz / 2 ch / S16LE. The sample buffer is the
 * DMIC host DMA ring owned by VoodooHDASof; the position comes from the host DMA linear
 * position (no interrupts), and the buffer-wrap time stamps are taken from a poll timer.
 */

#ifndef _VOODOO_HDA_SOF_ENGINE_H
#define _VOODOO_HDA_SOF_ENGINE_H

#include <IOKit/audio/IOAudioEngine.h>
#include <IOKit/IOTimerEventSource.h>

class VoodooHDASof;
class IOAudioStream;
class IOAudioControl;

#define SOF_ENGINE_POLL_MS		5
#define SOF_POLL_MAX_WRAPS		8	/* more in one poll (2.7 s) = position jumped, not a late poll */
#define SOF_ENGINE_INPUT_OFFSET		512	/* frames the HAL stays behind the DMA write position */

/* noise reduction of the second engine (RNNoise, mono) */
enum { kSofNrOff = 0, kSofNrLight = 1, kSofNrStrong = 2 };
#define SOF_NR_STRENGTH_MAX		100	/* user strength 0..100 %: band gain floor = -0.4 dB per % (100 = no floor) */
#define SOF_NR_STRENGTH_LIGHT		50	/* -20 dB, default */
#define SOF_NR_STRENGTH_KEY		"SofNrStrength"	/* registry property, set from user space (SofMicBar) */
#define SOF_RING_FRAMES			(SOF_DMIC_BUF_SIZE / SOF_DMIC_FRAME_BYTES)
#define SOF_NR_MAX_FEED			4096	/* a bigger forward jump skips ahead instead of denoising the gap */
#define SOF_NR_CHUNK			4096	/* longer reads are denoised in pieces of this size */
#define SOF_NR_MAX_AGE			(SOF_RING_FRAMES - 2048)	/* older input may be overwritten by DMA */
#define SOF_NR_PREROLL			(2 * RNNK_FRAME)	/* fed before a (re)start point: no silent gap */
#define SOF_NR_LIMIT			29204.0f	/* -1 dBFS in 16-bit scale */
#define SOF_NR_LIMIT_RELEASE		0.000208312f	/* 100 ms at 48 kHz */

/*
 * Near-voice gate (downward expander after RNNoise): speech quieter than the threshold (far
 * away in the room) is turned down, the user's own voice close to the mic passes untouched.
 * Registry: "SofNearGate" = 0 (off) or N = threshold -N dBFS (block RMS), N in 20..70.
 * "SofSpeechLevel" = M: the recent speech level is about -M dBFS (0 = no speech yet), for setting it.
 */
#define SOF_GATE_KEY			"SofNearGate"
#define SOF_LEVEL_KEY			"SofSpeechLevel"
#define SOF_GATE_MIN			20
#define SOF_GATE_MAX			70
#define SOF_GATE_HOLD_BLOCKS		25	/* 250 ms open after the last loud block: no chopped word ends */
#define SOF_GATE_FLOOR			0.0316228f	/* at most -30 dB */
#define SOF_GATE_FALL			0.85f	/* closing: at most -1.4 dB per 10 ms block */
#define SOF_LEVEL_VAD			0.6f	/* RNNoise voice probability that counts as speech */
#define SOF_LEVEL_DECAY			0.05f	/* speech level peak hold falls 5 dB/s */
#define SOF_LEVEL_PUBLISH_POLLS		50	/* 250 ms */

class VoodooHDASofEngine : public IOAudioEngine
{
	OSDeclareDefaultStructors(VoodooHDASofEngine)

public:
	bool initWithSof(VoodooHDASof *sof, UInt32 nrMode);
	/* the other engine on the same DMIC stream: input level and mute are one DSP setting */
	void setPeer(VoodooHDASofEngine *peer) { mPeer = peer; }
	virtual void free() override;
	virtual bool initHardware(IOService *provider) override;
	virtual void stop(IOService *provider) override;
	virtual IOReturn setProperties(OSObject *properties) override;

	virtual IOReturn performAudioEngineStart() override;
	virtual IOReturn performAudioEngineStop() override;
	virtual UInt32 getCurrentSampleFrame() override;
	virtual IOReturn performFormatChange(IOAudioStream *audioStream, const IOAudioStreamFormat *newFormat,
			const IOAudioSampleRate *newSampleRate) override;
	virtual IOReturn convertInputSamples(const void *sampleBuf, void *destBuf, UInt32 firstSampleFrame,
			UInt32 numSampleFrames, const IOAudioStreamFormat *streamFormat, IOAudioStream *audioStream) override;

private:
	VoodooHDASof *mSof;		/* retained */
	VoodooHDASofEngine *mPeer;	/* not retained; cleared by stop() */
	IOAudioControl *mVolCtl;	/* owned by the engine's control list */
	IOAudioControl *mMuteCtl;
	IOTimerEventSource *mPosTimer;
	UInt32 mLastBytes;		/* captureBytes() at the last poll */
	UInt32 mGen;			/* VoodooHDASof::captureGeneration() the time stamps belong to */
	uint64_t mMovedAt;		/* uptime (abs) when the position last moved */
	bool mStallReported;
	UInt32 mNrGen;			/* capture generation the NR state belongs to (under mNrLock) */
	bool mRunning;
	UInt32 mWraps;

	/* noise reduction (convertInputSamples, serialized by mNrLock) */
	IOLock *mNrLock;
	UInt32 mNrMode;
	bool mNrSync;			/* false: restart at the next read */
	UInt32 mNrInPos;		/* ring frame of the next input frame to feed */
	UInt32 mNrBlockStart;		/* ring frame of mNrIn[0] */
	UInt32 mNrFill;
	float *mNrIn;			/* RNNK_FRAME mono input frames */
	float *mNrBlk;			/* RNNK_FRAME output frames */
	float *mNrOut;			/* SOF_RING_FRAMES mono output, ring positions */
	UInt32 mNrBlocks;
	UInt32 mNrSkips;		/* forward jumps / overwritten input: skipped ahead */
	UInt32 mNrBehind;		/* reads entirely inside already denoised frames */
	UInt32 mNrMaxGap;		/* largest gap denoised in one read */
	double mHpX1, mHpX2, mHpY1, mHpY2;	/* 90 Hz high-pass before RNNoise */
	float mLimGain;				/* peak limiter after RNNoise */
	UInt32 mLimHits;
	volatile UInt32 mNrStrength;		/* requested by setProperties */
	UInt32 mNrStrengthApplied;		/* in RNNoise (set under mNrLock) */
	volatile UInt32 mGate;			/* requested "SofNearGate" (0 = off) */
	UInt32 mGateApplied;
	float mGateThr;				/* threshold block RMS, 16-bit scale; 0 = off */
	float mGateGain;
	UInt32 mGateHold;
	UInt32 mGateCut;			/* blocks turned down by 6 dB or more */
	volatile float mSpeechDb;		/* recent speech level peak, dBFS */
	UInt32 mLevelPublished;
	UInt32 mLevelPolls;
	void nrReset();
	void nrGate(float vad);
	void nrConvert(const void *sampleBuf, float *dst, UInt32 firstSampleFrame, UInt32 numSampleFrames);

	void pollPosition();
	bool createControls();
	void nrFeed(const SInt16 *ring, UInt32 endFrame);
	static IOReturn volumeChanged(OSObject *target, IOAudioControl *control, SInt32 oldValue, SInt32 newValue);
	static IOReturn muteChanged(OSObject *target, IOAudioControl *control, SInt32 oldValue, SInt32 newValue);
	static void posTimerFired(OSObject *owner, IOTimerEventSource *sender);
};

#endif /* _VOODOO_HDA_SOF_ENGINE_H */
