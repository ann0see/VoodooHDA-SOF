// SPDX-License-Identifier: BSD-3-Clause
/*
 * VoodooHDASof — Intel SOF (cAVS 2.5 / ADL) audio DSP support for VoodooHDA,
 * used for the DSP-attached digital microphones (DMIC).
 *
 * Register layout and boot sequence follow the Linux SOF Intel driver
 * (sound/soc/sof/intel/{hda.h,hda-dsp.c,hda-loader.c,hda-stream.c,hda-ctrl.c,cnl.c},
 * include/sound/hda_register.h, include/sound/sof/{header,info,stream}.h), whose SOF parts are dual licensed
 * "GPL-2.0-only OR BSD-3-Clause". Copyright(c) 2017-2022 Intel Corporation.
 *
 * Everything here is gated by the boot-arg -voodoosof; without it VoodooHDA behaves
 * exactly like stock.
 *   -voodoosof          enable
 *   -voodoosofdbg       verbose logging
 *   voodoosofstep=N     stop after milestone step N (default: highest implemented)
 *                       1 = read-only probe, 2 = DSP power-up + ROM init (then power down again),
 *                       3 = full firmware load until FW_READY, 4 = + IPC topology replay (and free),
 *                       5 = normal: topology loaded, the capture engines start/stop the DMIC
 *   voodoosofnr=0|1|2   noise-reduced second input device: none / on, 50 % (default) / on, 100 %
 *   voodoosofpm=0       keep the DSP in D0i0 while idle (default: D0i3 5 s after the last capture)
 */

#ifndef _VOODOO_HDA_SOF_H
#define _VOODOO_HDA_SOF_H

#include <libkern/c++/OSObject.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <IOKit/IOWorkLoop.h>
#include <IOKit/IOTimerEventSource.h>
#include <IOKit/IOLocks.h>

class VoodooHDADevice;
class IOPCIDevice;
struct _DmaMemory;

/* ---- PCI config space (hda.h) ---- */
#define SOF_PCI_PGCTL			0x44	/* == TCSEL on legacy HDA */
#define SOF_PCI_PGCTL_ADSPPGD		(1U << 2)
#define SOF_PCI_CGCTL			0x48
#define SOF_PCI_DEVC			0x78	/* INTEL_SCH_HDA_DEVC */
#define SOF_PCI_DEVC_NSNPEN		(1U << 11)
#define SOF_PCI_CGCTL_ADSPDCGE		(1U << 1)

/* ---- HDA BAR0 (hda_register.h, hda.h) ---- */
#define SOF_HDA_LLCH			0x14
#define SOF_HDA_INTCTL			0x20
#define SOF_CAP_HDR_VER(x)		(((x) >> 28) & 0xF)
#define SOF_CAP_HDR_ID(x)		(((x) >> 16) & 0xFFF)
#define SOF_CAP_HDR_NXT(x)		((x) & 0xFFFF)
#define SOF_GTS_CAP_ID			0x1
#define SOF_ML_CAP_ID			0x2
#define SOF_PP_CAP_ID			0x3
#define SOF_SPB_CAP_ID			0x4
#define SOF_DRSM_CAP_ID			0x5
#define SOF_MAX_CAPS			10
#define SOF_PP_PPCTL			0x04
#define SOF_PP_PPSTS			0x08
#define SOF_PPCTL_PIE			(1U << 31)
#define SOF_PPCTL_GPROCEN		(1U << 30)
#define SOF_ML_MLCD			0x04
#define SOF_ML_BASE			0x40
#define SOF_ML_INTERVAL			0x40
#define SOF_ML_LCAP			0x00
#define SOF_ML_LCTL			0x04
#define SOF_SPB_SPBFCCTL		0x04
#define SOF_SPB_SPIB(i)			((UInt32)(0x08 + 0x08 * (i)))
#define SOF_VS_EM2			0x1030
#define SOF_VS_EM2_L1SEN		(1U << 13)
#define SOF_VS_D0I3C			0x104A	/* 8 bit */
#define SOF_VS_D0I3C_CIP		0x01	/* command in progress */
#define SOF_VS_D0I3C_I3			0x04	/* D0i3 allowed */
#define SOF_VS_LTRP			0x1048
#define SOF_VS_LTRP_GB_MASK		0x3F
#define SOF_LTRP_GB_VALUE_US		95

/* stream descriptors */
#define SOF_SD_BASE			0x80
#define SOF_SD_SIZE			0x20
#define SOF_SD_OFFSET(i)		((UInt32)(SOF_SD_BASE + SOF_SD_SIZE * (i)))
#define SOF_SD_CTL			0x00
#define SOF_SD_STS			0x03
#define SOF_SD_LPIB			0x04
#define SOF_SD_CBL			0x08
#define SOF_SD_LVI			0x0C
#define SOF_SD_FIFOSIZE			0x10
#define SOF_SD_FORMAT			0x12
#define SOF_SD_BDLPL			0x18
#define SOF_SD_BDLPU			0x1C
#define SOF_SD_CTL_SRST			0x01
#define SOF_SD_CTL_DMA_START		0x02
#define SOF_SD_INT_MASK			0x1C	/* DESC_ERR | FIFO_ERR | COMPLETE */
#define SOF_SD_CTL_TAG_SHIFT		20
#define SOF_SD_CTL_TAG_MASK		(0xFU << SOF_SD_CTL_TAG_SHIFT)
#define SOF_CL_STREAM_FORMAT		0x40
#define SOF_BDL_SIZE			4096

/* ---- DSP BAR4 (hda.h) ---- */
#define SOF_DSP_BAR_REG			0x20	/* kIOPCIConfigBaseAddress4 */
#define SOF_DSP_REG_ADSPCS		0x04
#define SOF_DSP_REG_ADSPIC		0x08
#define SOF_DSP_REG_ADSPIS		0x0C
#define SOF_DSP_REG_ADSPIC2		0x10
#define SOF_DSP_REG_ADSPIS2		0x14
#define SOF_CNL_HIPCTDR			0xC0
#define SOF_CNL_HIPCTDA			0xC4
#define SOF_CNL_HIPCTDD			0xC8
#define SOF_CNL_HIPCIDR			0xD0
#define SOF_CNL_HIPCIDA			0xD4
#define SOF_CNL_HIPCIDD			0xD8
#define SOF_CNL_HIPCCTL			0xE8
#define SOF_IPC_BUSY			(1U << 31)	/* HIPCIDR / HIPCTDR */
#define SOF_IPC_DONE			(1U << 31)	/* HIPCIDA / HIPCTDA */
#define SOF_IPC_MSG_MASK		0x7FFFFFFFU
/* compact PM_GATE IPC (cnl_compact_ipc_compress): HIPCIDR type, flags in HIPCIDD (hda-ipc.h) */
#define SOF_IPC_MSG_COMPACT		(1U << 30)
#define SOF_IPC_PM_GATE_COMPACT		(0x8U << 24)
#define SOF_PM_NO_DMA_TRACE		(1U << 4)
#define SOF_PM_PPG			(1U << 2)	/* prevent power gating (D0i0) */
#define SOF_IDLE_D0I3_MS		5000		/* DSP to D0i3 this long after the last capture user */
#define SOF_DSP_MBOX_OFFSET		0x80000	/* SRAM window 0 */
#define SOF_DSP_MBOX_UPLINK_OFFSET	0x81000
#define SOF_SRAM_ROM_STATUS		(SOF_DSP_MBOX_OFFSET + 0x0)
#define SOF_SRAM_ROM_ERROR		(SOF_DSP_MBOX_OFFSET + 0x4)
#define SOF_ADSPCS_CRST(cm)		((cm) << 0)
#define SOF_ADSPCS_CSTALL(cm)		((cm) << 8)
#define SOF_ADSPCS_SPA(cm)		((cm) << 16)
#define SOF_ADSPCS_CPA(cm)		((cm) << 24)
#define SOF_ROM_IPC_CONTROL		0x01000000U
#define SOF_ROM_IPC_PURGE_FW		0x00004000U
#define SOF_FSR_STATE(x)		((x) & 0xFFFFFFU)
#define SOF_FSR_INIT_DONE		0x1
#define SOF_FSR_FW_ENTERED		0x5
#define SOF_SSP_BASE			0x10000
#define SOF_SSP_SIZE			0x1000
#define SOF_SSP_COUNT			3	/* TGL_SSP_COUNT */
#define SOF_SSP_SSC1			0x4
#define SOF_SSP_CBP_CFP			((1U << 25) | (1U << 24))

/* IPC3 */
#define SOF_IPC_FW_READY		0x70000000U
#define SOF_IPC_PANIC_MAGIC		0x0dead000U
#define SOF_IPC_PANIC_MAGIC_MASK	0x0ffff000U
#define SOF_EXT_MAN_MAGIC		0x6e614d58U	/* "XMan" */
#define SOF_IPC_MSG_MAX_SIZE		384
#define SOF_IPC_TIMEOUT_US		500000
#define SOF_MAX_RECOVERIES		3		/* DSP reboots after broken IPC, per boot */
#define SOF_STALL_MS			500		/* capture position frozen this long = stalled */
#define SOF_WATCH_MIN_GAP_MS		10000		/* at most one watchdog restart per 10 s */
#define SOF_MAX_WATCHDOG		5		/* watchdog restarts per boot */
#define SOF_IPC_EXT_WINDOW		1
#define SOF_EXT_MAN_ELEM_WINDOW		1
#define SOF_IPC_REGION_DOWNBOX		0	/* host -> DSP (host_box) */
#define SOF_IPC_REGION_UPBOX		1	/* DSP -> host (dsp_box) */
#define SOF_IPC_REGION_STREAM		4
#define SOF_SRAM_WINDOW_OFFSET(x)	(0x80000U + (UInt32)(x) * 0x20000U)
#define SOF_IPC_STREAM_PCM_PARAMS	0x60010000U
#define SOF_IPC_STREAM_TRIG_START	0x60040000U
#define SOF_IPC_STREAM_TRIG_STOP	0x60050000U
#define SOF_IPC_STREAM_PCM_FREE		0x60030000U

/* DMIC capture (from the reference trace: 48 kHz, 2 ch, S16, 64 KB buffer, 4 KB periods) */
#define SOF_DMIC_BUF_SIZE		0x10000
#define SOF_DMIC_PERIOD			0x1000
#define SOF_DMIC_FORMAT			0x0011	/* 48 kHz base, 16 bit, 2 ch */
#define SOF_DMIC_RATE			48000
#define SOF_DMIC_CHANNELS		2
#define SOF_DMIC_BITS			16
#define SOF_DMIC_FRAME_BYTES		(SOF_DMIC_CHANNELS * SOF_DMIC_BITS / 8)
/* the one capture format the DMA ring, PCM_PARAMS, the engines and RNNoise are built for */
static_assert(SOF_DMIC_FRAME_BYTES == 4, "the engines read S16 stereo frames");
static_assert(SOF_DMIC_BUF_SIZE % SOF_DMIC_PERIOD == 0 && SOF_DMIC_PERIOD % SOF_DMIC_FRAME_BYTES == 0,
	      "ring = whole periods = whole frames");
/* PCM_PARAMS payload offsets (after the 8-byte sof_ipc_cmd_hdr) */
#define SOF_PCMP_PHY_ADDR		24
#define SOF_PCMP_PAGES			28
#define SOF_PCMP_SIZE			32
#define SOF_PCMP_STREAM_TAG		64

/*
 * Capture gain: volume component 0x33 of the DMIC pipeline. Topology "Capture Volume":
 * 0..70 steps, -50 dB + 1 dB/step, step 0 = mute; "Capture Switch" 0/1.
 * Sent as sof_ipc_ctrl_data (SET_VALUE) built from the topology's volume / switch messages
 * (SofTopologyDesc::ctrlVolume / ctrlSwitch; #10 / #9 in the reference topology).
 */
#define SOF_VOL_STEPS			70
#define SOF_VOL_MIN_DB			(-50)
#define SOF_VOL_MAX_DB			20
#define SOF_VOL_DEFAULT			SOF_VOL_STEPS	/* what the reference trace sets (#10) */
#define SOF_CTRL_CHAN_VALUE(ch)		(88 + 8 * (ch))	/* payload offset of chanv[ch].value */

/* timeouts (hda.h) */
#define SOF_RESET_TIMEOUT_US		50000
#define SOF_PD_TIMEOUT_US		50000
#define SOF_INIT_TIMEOUT_US		500000
#define SOF_ROM_INIT_TIMEOUT_US		300000
#define SOF_BASEFW_TIMEOUT_US		3000000
#define SOF_BOOT_TIMEOUT_US		2000000
#define SOF_STREAM_RUN_TIMEOUT_US	300
#define SOF_FW_BOOT_ATTEMPTS		3
#define SOF_FW_DOWNLOAD_ATTEMPTS	3	/* whole load again when the ROM halts during the code loader DMA */
#define SOF_FW_RETRY_DELAY_MS		20

#define SOF_CORE0			1U	/* init_core_mask == host_managed_cores_mask */

/* Milestones (voodoosofstep) */
enum {
	kSofStepProbe = 1,	/* map BAR4, read-only register dump */
	kSofStepRom = 2,	/* core 0 power-up + ROM init, then power down again */
	kSofStepFw = 3,		/* code loader DMA, FW_ENTERED, FW_READY */
	kSofStepIpc = 4,	/* mailbox windows, replay the topology init, free it again (teardown) */
	kSofStepEngine = 5,	/* topology stays loaded, the capture engines drive the DMIC */
	kSofStepMax = kSofStepEngine
};

/*
 * Profile catalog, generated at build time by sof/profile_tool.py from sof/profiles.json (checked
 * there: references, IPC3 words and sizes, operation shapes, teardown vs init, duplicates,
 * ambiguous PCI matches, SHA-256). All read-only; one profile is chosen at start and never changes.
 */
struct SofReplayMsg {
	UInt32 cmd;
	UInt32 size;		/* including the 8-byte sof_ipc_cmd_hdr */
	const UInt8 *payload;	/* size - 8 bytes */
	const char *name;
};
struct SofSpan {
	UInt32 first;
	UInt32 count;
};
#include "VoodooHDASofLogic.h"
#define SOF_NO_CREATOR			SOF_LOGIC_NO_CREATOR
struct SofPlatformDesc {
	const char *id;
	const char *backend;		/* "ipc3-cavs": the only backend this driver has */
};
struct SofFirmwareDesc {
	const char *id;
	const unsigned char *data;
	const unsigned int *size;	/* the embedded blob's size symbol */
	UInt32 expectSize;		/* what the catalog saw; checked against *size at start */
	UInt32 abi;			/* checked against FW_READY */
};
struct SofTopologyDesc {
	const char *id;
	const SofReplayMsg *msgs;
	const UInt16 *creator;		/* per message: init index that created what it frees, or SOF_NO_CREATOR */
	UInt32 count;
	SofSpan init, pcmParams, start, stop, pcmFree, teardown;	/* in this order, covering msgs */
	UInt32 ctrlSwitch, ctrlVolume;		/* SET_VALUE messages inside init */
};
struct SofCaptureSpec {
	UInt32 rateHz, channels, bits, ringBytes, periodBytes;
};
struct SofProfileDesc {
	const char *id;
	const char *label;
	const char *status;		/* "reference-tested" or "candidate" */
	const SofPlatformDesc *platform;
	const SofFirmwareDesc *fw;
	const SofTopologyDesc *topo;
	SofCaptureSpec capture;
};
#define SOF_MATCH_SUBSYS		1U
#define SOF_MATCH_REV			2U
struct SofPciMatch {
	UInt16 vendor, device, subVendor, subDevice;
	UInt8 revision, flags;		/* SOF_MATCH_*: which of subsystem / revision the rule checks */
	UInt16 profile;			/* index into gSofProfiles */
};
struct SofPciId {
	UInt16 vendor, device;
};
struct SofUnsupported {
	UInt16 vendor, device;
	const char *reason;
};
/* what matching found for a controller (published as "SofMatch" on the VoodooHDA device) */
enum SofMatchState {
	kSofMatchNone = 0,		/* not an SOF candidate at all */
	kSofMatchMatched,
	kSofMatchCandidateNeedsOptIn,	/* only a "candidate" profile: needs -voodoosofcandidate */
	kSofMatchNoProfile,		/* a known DSP platform, but no profile for this machine */
	kSofMatchUnsupported,		/* known and refused (e.g. ACE/IPC4) */
	kSofMatchAmbiguous,
	kSofMatchBadProfile,		/* the profile does not fit this build (format, firmware size) */
};
struct SofMatch {
	SofMatchState state;
	const SofProfileDesc *profile;
	const char *reason;
};

struct SofStream {
	int index;		/* global SD index */
	int tag;		/* stream tag = per-direction index + 1 (DSP uses tag-1 as DMA id) */
	bool playback;
	UInt32 sd;		/* SD register offset in BAR0 */
	UInt32 size;
	int frags;
	struct _DmaMemory *buf;
	struct _DmaMemory *bdl;
};

class VoodooHDASof : public OSObject
{
	OSDeclareDefaultStructors(VoodooHDASof)
	friend struct SofReplayIo;

public:
	/* true when -voodoosof is present and the controller is a supported DSP part */
	static bool isEnabled(VoodooHDADevice *device);
	static bool isSofHardware(UInt32 deviceId);	/* a DSP platform's candidate PCI ID; silent, no boot-arg check */
	/* the one profile for this controller (PCI ID, subsystem, revision), or why there is none */
	static SofMatch matchDevice(UInt32 deviceId, UInt32 subsysId, UInt8 revision, bool candidateOk);
	static const char *matchStateName(SofMatchState s);
	static VoodooHDASof *withDevice(VoodooHDADevice *device);

	bool start();
	void stop();
	void shutdownQuick();	/* restart/shutdown: registers only, no IPC, never blocks on mLock */
	virtual void free() override;

	/* capture API for VoodooHDASofEngine (locked) */
	bool captureReady();
	bool captureStart();
	void captureStop();
	UInt32 captureFrame();
	UInt32 captureBytes();		/* host DMA linear position since capture start, bytes (wraps at 4 GB) */
	/* changes every time the DMIC stream is (re)started; engines re-anchor their time stamps */
	UInt32 captureGeneration() const { return mCaptureGen; }
	/* an engine saw the position frozen while capturing: restart the stream (rate limited, async) */
	void captureStalled();
	/* -voodoosofdbg only: "stall" stops the DMIC host DMA behind the driver's back, "ipc" marks IPC broken */
	bool testFault(const char *what);
	void *captureBuffer();
	bool setCaptureVolume(UInt32 level);	/* 0..SOF_VOL_STEPS */
	bool setCaptureMute(bool mute);
	/* voodoosofnr=0|1|2: no / light (default) / strong noise-reduced second input device */
	UInt32 nrMode() const { return mNrMode; }

private:
	VoodooHDADevice *mDev;		/* owner, not retained */
	IOPCIDevice *mPci;
	IOMemoryMap *mDspMap;
	volatile UInt8 *mDsp;
	IOByteCount mDspLen;
	IOByteCount mHdaLen;

	UInt32 mPpCap, mMlCap, mSpbCap, mDrsmCap, mGtsCap;	/* BAR0 offsets, 0 = absent */
	UInt32 mStep;
	bool mDbg;

	bool mDspPowered;		/* core 0 powered by us */
	bool mFwReady;
	bool mGatingDisabled;
	bool mDevcChanged;
	UInt16 mSavedDevc;
	bool mSavedEm2L1;
	UInt8 mSavedLtrp;
	bool mLow4G;			/* allocDma below 4 GB (boot streams, DMIC buffer + page table) */
	bool mLinuxIntBits;		/* SD int enables + BDL IOC exactly like Linux (always on) */
	SofStream mLoader;		/* code loader (playback) */
	SofStream mIccmax;		/* ICCMAX workaround (capture) */

	/* M3: IPC + DMIC */
	UInt32 mHostBox, mHostBoxSize;	/* DOWNBOX: host writes requests */
	UInt32 mDspBox, mDspBoxSize;	/* UPBOX: DSP writes replies/notifications */
	const SofProfileDesc *mProfile;	/* chosen in initWithDevice, immutable afterwards */
	bool mTopology;			/* init started, needs teardown */
	UInt32 mInitDone;		/* init messages acknowledged: teardown frees only what they created */
	bool mPcmParams;		/* PCM_PARAMS done, needs PCM_FREE */
	bool mCapturing;		/* host DMA + TRIG_START done */
	SofStream mDmic;		/* DMIC host capture stream */
	struct _DmaMemory *mPageTable;
	UInt32 mNotifyCount;
	UInt32 mLdp0;			/* host DMA linear position at capture start */
	IOLock *mLock;			/* IPC + capture state (engine runs on the audio workloop) */
	UInt32 mVolLevel;		/* last capture volume step sent */
	UInt32 mCaptureUsers;		/* engines running on the shared DMIC stream */
	UInt32 mNrMode;
	bool mMuted;

	/* idle power: D0i3 while nobody captures (hda_dsp_set_D0_state) */
	bool mPmEnabled;		/* boot-arg voodoosofpm=0 turns it off */
	bool mD0i3;			/* DSP is in D0i3 */
	bool mStopping;			/* no more idle timers */
	UInt32 mD0i3Entries;
	IOWorkLoop *mIdleLoop;		/* own workloop: the timer action takes mLock */
	IOTimerEventSource *mIdleTimer;
	bool waitD0i3cIdle();
	bool pmGate(UInt32 flags);
	bool setD0i3(bool enter);
	bool ensureD0();
	void leaveD0i3Hw();		/* D0I3C.I3 off at register level only (no PM_GATE) */

	/* IPC health: a timeout or failed D0i3 exit marks it broken; the next capture start reboots the DSP */
	bool mIpcBroken;
	UInt32 mRecoveries;

	/* watchdog: restarts a stalled or broken capture on mIdleLoop, never on the audio workloop */
	IOTimerEventSource *mWatchTimer;
	volatile UInt32 mWatchPending;
	bool mWatchActive;		/* watchFired is running: its own IPC failures must not schedule another run */
	volatile UInt32 mCaptureGen;
	uint64_t mLastWatchNs;
	UInt32 mWatchRuns;
	static void watchFired(OSObject *owner, IOTimerEventSource *sender);
	void scheduleWatch(const char *why);

	/* health counters, published as the "SofHealth" property of the VoodooHDA device */
	UInt32 mBootMs, mIpcTimeouts, mIpcErrors, mD0i3Exits, mCaptureStarts;
	UInt32 mRecoveriesOk, mRecoveriesFailed, mStalls;
	char mLastError[96];
	void setLastError(const char *fmt, ...) __attribute__((format(printf, 2, 3)));
	void publishHealth();
	void markIpcBroken(const char *why);
	bool recoverDsp();
	void armIdle();
	static void idleFired(OSObject *owner, IOTimerEventSource *sender);

	bool initWithDevice(VoodooHDADevice *device);
	bool mapDsp();
	void findCaps();
	void dumpConfig();
	void dumpState(const char *when);
	void dumpStreams();

	/* register access */
	UInt32 hda32(UInt32 off);
	UInt16 hda16(UInt32 off);
	UInt8 hda8(UInt32 off);
	void hdaW32(UInt32 off, UInt32 val);
	void hdaW16(UInt32 off, UInt16 val);
	void hdaW8(UInt32 off, UInt8 val);
	void hdaUpdate32(UInt32 off, UInt32 mask, UInt32 val);
	UInt32 dsp32(UInt32 off);
	void dspW32(UInt32 off, UInt32 val);
	void dspUpdate32(UInt32 off, UInt32 mask, UInt32 val);
	void pciUpdate32(UInt32 off, UInt32 mask, UInt32 val);
	bool pollHda(UInt32 off, UInt32 mask, UInt32 want, UInt32 timeoutUs, UInt32 *last = NULL);
	bool pollDsp(UInt32 off, UInt32 mask, UInt32 want, UInt32 timeoutUs, UInt32 *last = NULL);

	/* controller / DSP core (hda-ctrl.c, hda-dsp.c) */
	void clockPowerGating(bool enable);
	bool corePowerUp(UInt32 cm);
	bool coreRun(UInt32 cm);
	bool coreIsEnabled(UInt32 cm);
	bool coreStallReset(UInt32 cm);
	bool coreResetPowerDown(UInt32 cm);
	void sspSetConsumer();

	/* streams (hda-stream.c, hda-loader.c) */
	bool pickStreams();
	struct _DmaMemory *allocDma(UInt32 size, const char *what);
	bool streamAlloc(SofStream *s, UInt32 size, const char *what);
	void streamFree(SofStream *s);
	int streamSetupBdl(SofStream *s);
	bool streamReset(SofStream *s);
	bool loaderPrepare(const UInt8 *fw, UInt32 fwSize);
	bool loaderTrigger(bool start);
	void loaderCleanup();
	bool iccmaxStart();
	void iccmaxCleanup();

	/* boot (hda-loader.c, cnl.c, ipc3.c) */
	bool clDspInit(int tag);
	bool bootFirmware();
	bool traceCopy(UInt32 *lastFsr);
	bool waitFwReady();
	void restoreDevc();
	void abortBoot(const char *why);
	void powerDownDsp();

	/* M3: IPC3 (cnl.c, hda-ipc.c, ipc3.c) */
	bool parseExtManWindows();
	bool parseExtData();
	bool parseExtDataAt(UInt32 off);
	void mboxWrite(UInt32 off, const void *buf, UInt32 len);
	void mboxRead(UInt32 off, void *buf, UInt32 len);
	bool ipcTx(UInt32 cmd, const UInt8 *payload, UInt32 size, void *reply, UInt32 replyMax);
	void serviceNotification();
	bool replay(SofSpan span);
	bool replayInit();
	bool replayOne(UInt32 idx, const UInt8 *payloadOverride = NULL);
	void teardownTopology();
	bool sendCtrl(UInt32 replayIdx, UInt32 value, const char *what);

	/* M3: DMIC capture (hda-pcm.c, hda-stream.c, ipc3-pcm.c, sof-utils.c) */
	bool dmicAlloc();
	bool dmicSendPcmParams();
	void dmicRestoreControls();
	void dmicHostDmaStart();
	void dmicFree();
	bool dmicHwParams();
	void dmicHwStop();
	bool dmicStart();
	void dmicStop();
};

#endif /* _VOODOO_HDA_SOF_H */
