// SPDX-License-Identifier: BSD-3-Clause
/*
 * VoodooHDASof — see VoodooHDASof.h.
 *
 * Boot (once, at VoodooHDA start): port of hda_dsp_cl_boot_firmware_iccmax():
 *   pre_fw_run (clock/power gating off) -> ICCMAX capture stream -> code loader stream
 *   -> cl_dsp_init (core 0 power up, ROM IPC purge, run, ROM INIT_DONE)
 *   -> code loader DMA -> FW_ENTERED -> cleanup -> FW_READY (IPC3) -> post_fw_run.
 * Then the IPC3 topology captured from Linux is replayed (sof_replay.cpp, generated from
 * sof/ipc-replay.json) and the DMIC host stream is set up; VoodooHDASofEngine starts and
 * stops the PCM. While nobody captures, the DSP idles in D0i3.
 *
 * Deliberate differences from Linux, to stay out of VoodooHDA's interrupt path:
 *   - no INTCTL, PPCTL.PIE, HIPCCTL or ADSPIC: IPC and DMA positions are polled.
 *   - the code loader and ICCMAX streams borrow VoodooHDA's (idle at boot) SD(ISS) and SD0
 *     with Linux's tags, the only combination the ROM accepted; the DMIC host stream uses
 *     the highest input SD, which VoodooHDA never uses.
 */

#include "VoodooHDASof.h"
#include "VoodooHDADevice.h"

#include <IOKit/IOLib.h>
#include <IOKit/pci/IOPCIDevice.h>
#include <pexpert/pexpert.h>

#include <stdarg.h>

#define SOFLOG(fmt, ...)	IOLog("VoodooHDA SOF: " fmt "\n", ##__VA_ARGS__)
#define SOFDBG(fmt, ...)	do { if (mDbg) SOFLOG(fmt, ##__VA_ARGS__); } while (0)

#define INTEL_VID		0x8086U

/* generated from sof/profiles.json (sof/profile_tool.py): the controllers this port was checked against */
extern "C" {
extern const SofProfileDesc gSofProfiles[];
extern const unsigned int gSofProfileCount;
extern const SofPciMatch gSofPciMatches[];
extern const unsigned int gSofPciMatchCount;
extern const SofPciId gSofPlatformPci[];
extern const unsigned int gSofPlatformPciCount;
extern const SofUnsupported gSofUnsupported[];
extern const unsigned int gSofUnsupportedCount;
extern const unsigned int gSofCatalogSchema;
}

/* struct sof_bdl / sof_intel_dsp_bdl */
struct SofBdlEntry {
	UInt32 addrLo;
	UInt32 addrHi;
	UInt32 size;
	UInt32 ioc;
} __attribute__((packed));

/* include/sound/sof/info.h */
struct SofIpcFwVersion {
	UInt32 hdrSize;
	UInt16 major, minor, micro, build;
	UInt8 date[12];
	UInt8 time[10];
	UInt8 tag[6];
	UInt32 abiVersion;
	UInt32 srcHash;
	UInt32 reserved[3];
} __attribute__((packed));

struct SofIpcFwReady {
	UInt32 hdrSize;
	UInt32 hdrCmd;
	UInt32 dspboxOffset;
	UInt32 hostboxOffset;
	UInt32 dspboxSize;
	UInt32 hostboxSize;
	SofIpcFwVersion version;
	UInt64 flags;
	UInt32 reserved[4];
} __attribute__((packed));

OSDefineMetaClassAndStructors(VoodooHDASof, OSObject)

static void sofFreeDma(DmaMemory *d);

/* ============================================================================ */
/* setup                                                                        */
/* ============================================================================ */

const char *VoodooHDASof::matchStateName(SofMatchState st)
{
	switch (st) {
	case kSofMatchMatched:			return "matched";
	case kSofMatchCandidateNeedsOptIn:	return "candidate-needs-opt-in";
	case kSofMatchNoProfile:		return "no-validated-profile";
	case kSofMatchUnsupported:		return "unsupported";
	case kSofMatchAmbiguous:		return "ambiguous";
	case kSofMatchBadProfile:		return "profile-does-not-fit-this-build";
	default:				return "not-sof-hardware";
	}
}

/*
 * Plan 16.2. The most specific rule wins (a subsystem and a revision each make a rule more
 * specific); two rules of the same specificity that select different profiles are ambiguous and
 * nothing is picked. profile_tool.py refuses such catalogs already; this refuses them again. A
 * profile's backend, capture format and firmware size must be what this build was made for.
 * Nothing here touches the hardware.
 */
SofMatch VoodooHDASof::matchDevice(UInt32 deviceId, UInt32 subsysId, UInt8 revision, bool candidateOk)
{
	SofMatch r = { kSofMatchNone, NULL, "" };
	UInt16 ven = (UInt16)(deviceId & 0xFFFF), dev = (UInt16)(deviceId >> 16);
	UInt16 subVen = (UInt16)(subsysId & 0xFFFF), subDev = (UInt16)(subsysId >> 16);
	UInt32 idx = 0;

	for (unsigned i = 0; i < gSofUnsupportedCount; i++)
		if (gSofUnsupported[i].vendor == ven && gSofUnsupported[i].device == dev) {
			r.state = kSofMatchUnsupported;
			r.reason = gSofUnsupported[i].reason;
			return r;
		}
	switch (sofBestMatch(gSofPciMatches, gSofPciMatchCount, gSofProfileCount, ven, dev, subVen, subDev, revision, &idx)) {
	case 1:
		r.state = kSofMatchMatched;
		r.profile = &gSofProfiles[idx];
		break;
	case 2:
		r.state = kSofMatchAmbiguous;
		break;
	default:
		break;
	}
	if (r.state == kSofMatchAmbiguous) {
		r.profile = NULL;
		r.reason = "two profiles match with the same specificity";
		return r;
	}
	if (!r.profile) {
		for (unsigned i = 0; i < gSofPlatformPciCount; i++)
			if (gSofPlatformPci[i].vendor == ven && gSofPlatformPci[i].device == dev) {
				r.state = kSofMatchNoProfile;
				r.reason = "a known DSP platform, but no profile matches this machine";
			}
		return r;
	}
	const SofProfileDesc *p = r.profile;
	if (!p->platform || !p->fw || !p->topo || !p->fw->data || !p->fw->size || *p->fw->size != p->fw->expectSize ||
	    strcmp(p->platform->backend, "ipc3-cavs") != 0 ||
	    p->capture.rateHz != SOF_DMIC_RATE || p->capture.channels != SOF_DMIC_CHANNELS ||
	    p->capture.bits != SOF_DMIC_BITS || p->capture.ringBytes != SOF_DMIC_BUF_SIZE ||
	    p->capture.periodBytes != SOF_DMIC_PERIOD) {
		r.state = kSofMatchBadProfile;
		r.reason = "backend, capture format or firmware size differs from this build";
		r.profile = NULL;
		return r;
	}
	if (strcmp(p->status, "reference-tested") != 0 && !candidateOk) {
		r.state = kSofMatchCandidateNeedsOptIn;
		r.reason = "candidate profile (not tested on this machine): add -voodoosofcandidate to try it";
		return r;		/* the profile is named, but not used */
	}
	r.reason = p->status;
	return r;
}

bool VoodooHDASof::isEnabled(VoodooHDADevice *device)
{
	UInt32 dummy = 0;

	if (!device || !device->mPciNub || !PE_parse_boot_argn("-voodoosof", &dummy, sizeof dummy))
		return false;
	bool optIn = PE_parse_boot_argn("-voodoosofcandidate", &dummy, sizeof dummy);
	UInt8 rev = device->mPciNub->configRead8(kIOPCIConfigRevisionID);
	SofMatch m = matchDevice(device->mDeviceId, device->mSubDeviceId, rev, optIn);

	/* "SofMatch" on the device: why SOF is (not) used, also when it stays off (plan 19, 23) */
	OSDictionary *d = OSDictionary::withCapacity(6);
	if (d) {
		struct { const char *k; const char *v; } str[] = {
			{ "MatchState", matchStateName(m.state) }, { "Reason", m.reason ? m.reason : "" },
			{ "Profile", m.profile ? m.profile->id : "none" },
		};
		for (size_t i = 0; i < sizeof str / sizeof str[0]; i++) {
			OSString *o = OSString::withCString(str[i].v);
			if (o) {
				d->setObject(str[i].k, o);
				o->release();
			}
		}
		OSNumber *n = OSNumber::withNumber((unsigned long long)gSofCatalogSchema, 32);
		if (n) {
			d->setObject("SchemaVersion", n);
			n->release();
		}
		device->setProperty("SofMatch", d);
		d->release();
	}
	if (m.state == kSofMatchMatched)
		return true;
	SOFLOG("-voodoosof set, controller %08x subsys %08x rev %02x: %s%s%s%s%s; SOF disabled",
	       (unsigned)device->mDeviceId, (unsigned)device->mSubDeviceId, (unsigned)rev, matchStateName(m.state),
	       m.reason && m.reason[0] ? " (" : "", m.reason ? m.reason : "", m.reason && m.reason[0] ? ")" : "",
	       m.profile ? ", profile named but not used" : "");
	return false;
}

bool VoodooHDASof::isSofHardware(UInt32 deviceId)
{
	UInt16 ven = (UInt16)(deviceId & 0xFFFF), dev = (UInt16)(deviceId >> 16);
	for (unsigned i = 0; i < gSofPlatformPciCount; i++)
		if (gSofPlatformPci[i].vendor == ven && gSofPlatformPci[i].device == dev)
			return true;
	return false;
}

VoodooHDASof *VoodooHDASof::withDevice(VoodooHDADevice *device)
{
	VoodooHDASof *sof = new VoodooHDASof;

	if (sof && !sof->initWithDevice(device)) {
		sof->release();
		sof = NULL;
	}
	return sof;
}

bool VoodooHDASof::initWithDevice(VoodooHDADevice *device)
{
	UInt32 val = 0;

	if (!OSObject::init() || !device || !device->mPciNub || !device->mRegBase || !device->mBarMap)
		return false;
	mDev = device;
	mPci = device->mPciNub;
	{
		UInt32 dummy = 0;
		SofMatch m = matchDevice(device->mDeviceId, device->mSubDeviceId,
					 device->mPciNub->configRead8(kIOPCIConfigRevisionID),
					 PE_parse_boot_argn("-voodoosofcandidate", &dummy, sizeof dummy));
		if (m.state != kSofMatchMatched || !m.profile)
			return false;
		mProfile = m.profile;
	}
	mHdaLen = device->mBarMap->getLength();
	mDbg = PE_parse_boot_argn("-voodoosofdbg", &val, sizeof val);
	mStep = kSofStepMax;
	if (PE_parse_boot_argn("voodoosofstep", &val, sizeof val) && val >= 1 && val <= kSofStepMax)
		mStep = val;
	mLoader.index = mIccmax.index = mDmic.index = -1;
	mVolLevel = SOF_VOL_DEFAULT;
	mNrMode = 1;
	if (PE_parse_boot_argn("voodoosofnr", &val, sizeof val) && val <= 2)
		mNrMode = val;
	mPmEnabled = true;
	if (PE_parse_boot_argn("voodoosofpm", &val, sizeof val) && val == 0)
		mPmEnabled = false;
	mLock = IOLockAlloc();
	if (!mLock)
		return false;
	return true;
}

/* ============================================================================ */
/* register access                                                              */
/* ============================================================================ */

UInt32 VoodooHDASof::hda32(UInt32 off)
{
	if (off + 4 > mHdaLen)
		return 0xFFFFFFFFU;
	return *(volatile UInt32 *)((UInt8 *)mDev->mRegBase + off);
}

UInt16 VoodooHDASof::hda16(UInt32 off)
{
	if (off + 2 > mHdaLen)
		return 0xFFFF;
	return *(volatile UInt16 *)((UInt8 *)mDev->mRegBase + off);
}

UInt8 VoodooHDASof::hda8(UInt32 off)
{
	if (off + 1 > mHdaLen)
		return 0xFF;
	return *(volatile UInt8 *)((UInt8 *)mDev->mRegBase + off);
}

void VoodooHDASof::hdaW32(UInt32 off, UInt32 val)
{
	if (off + 4 <= mHdaLen)
		*(volatile UInt32 *)((UInt8 *)mDev->mRegBase + off) = val;
}

void VoodooHDASof::hdaW16(UInt32 off, UInt16 val)
{
	if (off + 2 <= mHdaLen)
		*(volatile UInt16 *)((UInt8 *)mDev->mRegBase + off) = val;
}

void VoodooHDASof::hdaW8(UInt32 off, UInt8 val)
{
	if (off + 1 <= mHdaLen)
		*(volatile UInt8 *)((UInt8 *)mDev->mRegBase + off) = val;
}

void VoodooHDASof::hdaUpdate32(UInt32 off, UInt32 mask, UInt32 val)
{
	hdaW32(off, (hda32(off) & ~mask) | (val & mask));
}

UInt32 VoodooHDASof::dsp32(UInt32 off)
{
	if (!mDsp || off + 4 > mDspLen)
		return 0xFFFFFFFFU;
	return *(volatile UInt32 *)(mDsp + off);
}

void VoodooHDASof::dspW32(UInt32 off, UInt32 val)
{
	if (mDsp && off + 4 <= mDspLen)
		*(volatile UInt32 *)(mDsp + off) = val;
}

void VoodooHDASof::dspUpdate32(UInt32 off, UInt32 mask, UInt32 val)
{
	dspW32(off, (dsp32(off) & ~mask) | (val & mask));
}

void VoodooHDASof::pciUpdate32(UInt32 off, UInt32 mask, UInt32 val)
{
	UInt32 old = mPci->configRead32((UInt8)off);
	UInt32 nv = (old & ~mask) | (val & mask);

	if (nv != old)
		mPci->configWrite32((UInt8)off, nv);
	SOFDBG("pci[0x%02x] %08x -> %08x", (unsigned)off, (unsigned)old, (unsigned)nv);
}

/* Poll until (reg & mask) == want. Short timeouts spin, long ones sleep in 1 ms steps. */
bool VoodooHDASof::pollHda(UInt32 off, UInt32 mask, UInt32 want, UInt32 timeoutUs, UInt32 *last)
{
	UInt32 v = 0, waited = 0;
	bool spin = timeoutUs <= 2000;

	for (;;) {
		v = hda32(off);
		if ((v & mask) == want)
			break;
		if (waited >= timeoutUs)
			break;
		if (spin) { IODelay(10); waited += 10; } else { IOSleep(1); waited += 1000; }
	}
	if (last)
		*last = v;
	return (v & mask) == want;
}

bool VoodooHDASof::pollDsp(UInt32 off, UInt32 mask, UInt32 want, UInt32 timeoutUs, UInt32 *last)
{
	UInt32 v = 0, waited = 0;
	bool spin = timeoutUs <= 2000;

	for (;;) {
		v = dsp32(off);
		if ((v & mask) == want)
			break;
		if (waited >= timeoutUs)
			break;
		if (spin) { IODelay(10); waited += 10; } else { IOSleep(1); waited += 1000; }
	}
	if (last)
		*last = v;
	return (v & mask) == want;
}

/* ============================================================================ */
/* probe                                                                        */
/* ============================================================================ */

bool VoodooHDASof::mapDsp()
{
	UInt32 lo = mPci->configRead32(SOF_DSP_BAR_REG);
	UInt32 hi = mPci->configRead32(SOF_DSP_BAR_REG + 4);

	SOFDBG("BAR4 config: %08x %08x", (unsigned)hi, (unsigned)lo);
	mDspMap = mPci->mapDeviceMemoryWithRegister(SOF_DSP_BAR_REG);	/* uncached by default */
	if (!mDspMap) {
		SOFLOG("error: mapDeviceMemoryWithRegister(BAR4) failed");
		return false;
	}
	mDsp = (volatile UInt8 *)mDspMap->getVirtualAddress();
	mDspLen = mDspMap->getLength();
	SOFDBG("BAR4 mapped: phys 0x%llx len 0x%llx",
	       (unsigned long long)mDspMap->getPhysicalAddress(), (unsigned long long)mDspLen);
	if (!mDsp || mDspLen < SOF_DSP_MBOX_OFFSET + 0x20000) {
		SOFLOG("error: BAR4 too small or unmapped");
		return false;
	}
	return true;
}

/* Walk the HDA extended capability list (snd_hdac_bus_parse_capabilities). */
void VoodooHDASof::findCaps()
{
	UInt32 offset = hda16(SOF_HDA_LLCH);

	for (int n = 0; offset && n <= SOF_MAX_CAPS; n++) {
		if ((offset & 3) || offset + 4 > mHdaLen) {
			SOFLOG("cap: bad offset 0x%x, stop", (unsigned)offset);
			break;
		}
		UInt32 cap = hda32(offset);
		if (cap == 0xFFFFFFFFU) {
			SOFLOG("cap: invalid read at 0x%x", (unsigned)offset);
			break;
		}
		UInt32 id = SOF_CAP_HDR_ID(cap);
		const char *name = NULL;
		switch (id) {
		case SOF_GTS_CAP_ID:  name = "GTS";  mGtsCap = offset;  break;
		case SOF_ML_CAP_ID:   name = "ML";   mMlCap = offset;   break;
		case SOF_PP_CAP_ID:   name = "PP";   mPpCap = offset;   break;
		case SOF_SPB_CAP_ID:  name = "SPB";  mSpbCap = offset;  break;
		case SOF_DRSM_CAP_ID: name = "DRSM"; mDrsmCap = offset; break;
		}
		SOFDBG("cap @0x%04x: hdr %08x id %u (%s) ver %u next 0x%x", (unsigned)offset, (unsigned)cap,
		       (unsigned)id, name ? name : "?", (unsigned)SOF_CAP_HDR_VER(cap),
		       (unsigned)SOF_CAP_HDR_NXT(cap));
		if (!name)		/* Linux stops on unknown ids as well */
			break;
		offset = SOF_CAP_HDR_NXT(cap);
	}
}

void VoodooHDASof::dumpStreams()
{
	SOFLOG("streams: ISS=%d OSS=%d BSS=%d (SD n regs at 0x80 + n*0x20)",
	       mDev->mInStreamsSup, mDev->mOutStreamsSup, mDev->mBiStreamsSup);
	for (int i = 0; i < mDev->mNumChannels; i++) {
		Channel *ch = &mDev->mChannels[i];
		SOFLOG("  VoodooHDA channel %d: %s SD%d (regs 0x%03x) tag %d", i,
		       ch->direction == PCMDIR_PLAY ? "play" : "rec ", ch->off >> 5, 0x80 + ch->off,
		       ch->streamId);
	}
}

/* Config space as left by firmware (captured before VoodooHDA's writes) vs now. */
void VoodooHDASof::dumpConfig()
{
	if (!mDev->mOrigPciCfgValid) {
		SOFLOG("cfg: original config space not captured");
		return;
	}
	const UInt32 *o = mDev->mOrigPciCfg;
	for (int i = 0x40 / 4; i < 64; i += 8)
		SOFLOG("cfg fw  %02x: %08x %08x %08x %08x %08x %08x %08x %08x", i * 4,
		       (unsigned)o[i], (unsigned)o[i + 1], (unsigned)o[i + 2], (unsigned)o[i + 3],
		       (unsigned)o[i + 4], (unsigned)o[i + 5], (unsigned)o[i + 6], (unsigned)o[i + 7]);
	for (int i = 0; i < 64; i++) {
		UInt32 now = mPci->configRead32((UInt8)(i * 4));
		if (now != o[i])
			SOFLOG("cfg diff %02x: fw %08x -> now %08x", i * 4, (unsigned)o[i], (unsigned)now);
	}
}

void VoodooHDASof::dumpState(const char *when)
{
	SOFLOG("---- state (%s) ----", when);
	SOFLOG("pci: cmd %04x class %08x PGCTL(0x44) %08x CGCTL(0x48) %08x",
	       mPci->configRead16(kIOPCIConfigCommand), (unsigned)mPci->configRead32(kIOPCIConfigRevisionID),
	       (unsigned)mPci->configRead32(SOF_PCI_PGCTL), (unsigned)mPci->configRead32(SOF_PCI_CGCTL));
	SOFLOG("hda: GCAP %04x GCTL %08x INTCTL %08x INTSTS %08x EM2 %08x LTRP %02x D0I3C %02x",
	       (unsigned)hda16(0x00), (unsigned)hda32(0x08), (unsigned)hda32(0x20), (unsigned)hda32(0x24),
	       (unsigned)hda32(SOF_VS_EM2), (unsigned)hda8(SOF_VS_LTRP), (unsigned)hda8(SOF_VS_D0I3C));
	if (mPpCap)
		SOFLOG("pp:  PPCH %08x PPCTL %08x PPSTS %08x", (unsigned)hda32(mPpCap),
		       (unsigned)hda32(mPpCap + SOF_PP_PPCTL), (unsigned)hda32(mPpCap + SOF_PP_PPSTS));
	if (mMlCap) {
		UInt32 links = (hda32(mMlCap + SOF_ML_MLCD) & 0x1F) + 1;
		SOFLOG("ml:  MLCD %08x (%u links)", (unsigned)hda32(mMlCap + SOF_ML_MLCD), (unsigned)links);
		for (UInt32 l = 0; l < links && l < 8; l++) {
			UInt32 base = mMlCap + SOF_ML_BASE + l * SOF_ML_INTERVAL;
			SOFLOG("  link %u: LCAP %08x LCTL %08x", (unsigned)l, (unsigned)hda32(base + SOF_ML_LCAP),
			       (unsigned)hda32(base + SOF_ML_LCTL));
		}
	}
	if (mDsp) {
		UInt32 cs = dsp32(SOF_DSP_REG_ADSPCS);
		SOFLOG("dsp: ADSPCS %08x (CRST %02x CSTALL %02x SPA %02x CPA %02x)", (unsigned)cs,
		       (unsigned)(cs & 0xFF), (unsigned)((cs >> 8) & 0xFF), (unsigned)((cs >> 16) & 0xFF),
		       (unsigned)((cs >> 24) & 0xFF));
		SOFLOG("dsp: ADSPIC %08x ADSPIS %08x ADSPIC2 %08x ADSPIS2 %08x",
		       (unsigned)dsp32(SOF_DSP_REG_ADSPIC), (unsigned)dsp32(SOF_DSP_REG_ADSPIS),
		       (unsigned)dsp32(SOF_DSP_REG_ADSPIC2), (unsigned)dsp32(SOF_DSP_REG_ADSPIS2));
		SOFLOG("ipc: TDR %08x TDA %08x TDD %08x IDR %08x IDA %08x IDD %08x CTL %08x",
		       (unsigned)dsp32(SOF_CNL_HIPCTDR), (unsigned)dsp32(SOF_CNL_HIPCTDA),
		       (unsigned)dsp32(SOF_CNL_HIPCTDD), (unsigned)dsp32(SOF_CNL_HIPCIDR),
		       (unsigned)dsp32(SOF_CNL_HIPCIDA), (unsigned)dsp32(SOF_CNL_HIPCIDD),
		       (unsigned)dsp32(SOF_CNL_HIPCCTL));
		/* SRAM windows are only meaningful (and only touched) once core 0 is powered. */
		if (cs & SOF_ADSPCS_CPA(SOF_CORE0))
			SOFLOG("sram: ext rom status %08x %08x %08x %08x %08x %08x %08x %08x",
			       (unsigned)dsp32(SOF_DSP_MBOX_OFFSET + 0x00), (unsigned)dsp32(SOF_DSP_MBOX_OFFSET + 0x04),
			       (unsigned)dsp32(SOF_DSP_MBOX_OFFSET + 0x08), (unsigned)dsp32(SOF_DSP_MBOX_OFFSET + 0x0C),
			       (unsigned)dsp32(SOF_DSP_MBOX_OFFSET + 0x10), (unsigned)dsp32(SOF_DSP_MBOX_OFFSET + 0x14),
			       (unsigned)dsp32(SOF_DSP_MBOX_OFFSET + 0x18), (unsigned)dsp32(SOF_DSP_MBOX_OFFSET + 0x1C));
		else
			SOFLOG("sram: core 0 not powered, SRAM window not read");
	}
}

/* ============================================================================ */
/* controller / DSP core                                                        */
/* ============================================================================ */

/* hda_dsp_ctrl_clock_power_gating() — pre_fw_run(false) / post_fw_run(true) */
void VoodooHDASof::clockPowerGating(bool enable)
{
	pciUpdate32(SOF_PCI_CGCTL, SOF_PCI_CGCTL_ADSPDCGE, enable ? SOF_PCI_CGCTL_ADSPDCGE : 0);
	if (!enable) {
		mSavedEm2L1 = (hda32(SOF_VS_EM2) & SOF_VS_EM2_L1SEN) != 0;
		hdaUpdate32(SOF_VS_EM2, SOF_VS_EM2_L1SEN, 0);
	} else if (mSavedEm2L1) {
		hdaUpdate32(SOF_VS_EM2, SOF_VS_EM2_L1SEN, SOF_VS_EM2_L1SEN);
	}
	pciUpdate32(SOF_PCI_PGCTL, SOF_PCI_PGCTL_ADSPPGD, enable ? 0 : SOF_PCI_PGCTL_ADSPPGD);
	mGatingDisabled = !enable;
}

bool VoodooHDASof::coreIsEnabled(UInt32 cm)
{
	UInt32 v = dsp32(SOF_DSP_REG_ADSPCS);

	return (v & SOF_ADSPCS_SPA(cm)) == SOF_ADSPCS_SPA(cm) &&
	       (v & SOF_ADSPCS_CPA(cm)) == SOF_ADSPCS_CPA(cm) &&
	       !(v & SOF_ADSPCS_CRST(cm)) && !(v & SOF_ADSPCS_CSTALL(cm));
}

/* hda_dsp_core_power_up() */
bool VoodooHDASof::corePowerUp(UInt32 cm)
{
	UInt32 v;

	dspUpdate32(SOF_DSP_REG_ADSPCS, SOF_ADSPCS_SPA(cm), SOF_ADSPCS_SPA(cm));
	if (!pollDsp(SOF_DSP_REG_ADSPCS, SOF_ADSPCS_CPA(cm), SOF_ADSPCS_CPA(cm), SOF_RESET_TIMEOUT_US, &v)) {
		SOFLOG("error: core power up timeout, ADSPCS %08x", (unsigned)v);
		return false;
	}
	mDspPowered = true;
	SOFDBG("core power up: ADSPCS %08x", (unsigned)v);
	return true;
}

/* hda_dsp_core_run(): reset leave + unstall */
bool VoodooHDASof::coreRun(UInt32 cm)
{
	UInt32 v;

	dspUpdate32(SOF_DSP_REG_ADSPCS, SOF_ADSPCS_CRST(cm), 0);
	if (!pollDsp(SOF_DSP_REG_ADSPCS, SOF_ADSPCS_CRST(cm), 0, SOF_RESET_TIMEOUT_US, &v)) {
		SOFLOG("error: core reset leave timeout, ADSPCS %08x", (unsigned)v);
		return false;
	}
	dspUpdate32(SOF_DSP_REG_ADSPCS, SOF_ADSPCS_CSTALL(cm), 0);
	if (!coreIsEnabled(cm)) {
		SOFLOG("error: core not enabled after run, ADSPCS %08x", (unsigned)dsp32(SOF_DSP_REG_ADSPCS));
		coreStallReset(cm);
		return false;
	}
	SOFDBG("core run: ADSPCS %08x", (unsigned)dsp32(SOF_DSP_REG_ADSPCS));
	return true;
}

/* hda_dsp_core_stall_reset() */
bool VoodooHDASof::coreStallReset(UInt32 cm)
{
	UInt32 v;

	dspUpdate32(SOF_DSP_REG_ADSPCS, SOF_ADSPCS_CSTALL(cm), SOF_ADSPCS_CSTALL(cm));
	dspUpdate32(SOF_DSP_REG_ADSPCS, SOF_ADSPCS_CRST(cm), SOF_ADSPCS_CRST(cm));
	if (!pollDsp(SOF_DSP_REG_ADSPCS, SOF_ADSPCS_CRST(cm), SOF_ADSPCS_CRST(cm), SOF_RESET_TIMEOUT_US, &v)) {
		SOFLOG("error: core reset enter timeout, ADSPCS %08x", (unsigned)v);
		return false;
	}
	return true;
}

/* hda_dsp_core_reset_power_down() */
bool VoodooHDASof::coreResetPowerDown(UInt32 cm)
{
	UInt32 v;
	bool ok = coreStallReset(cm);

	dspUpdate32(SOF_DSP_REG_ADSPCS, SOF_ADSPCS_SPA(cm), 0);
	if (!pollDsp(SOF_DSP_REG_ADSPCS, SOF_ADSPCS_CPA(cm), 0, SOF_PD_TIMEOUT_US, &v)) {
		SOFLOG("error: core power down timeout, ADSPCS %08x", (unsigned)v);
		ok = false;
	} else {
		mDspPowered = false;
	}
	SOFDBG("core reset+power down: ADSPCS %08x", (unsigned)dsp32(SOF_DSP_REG_ADSPCS));
	return ok;
}

/* hda_ssp_set_cbp_cfp(): all SSPs to clock consumer mode once the DSP is powered */
void VoodooHDASof::sspSetConsumer()
{
	for (UInt32 i = 0; i < SOF_SSP_COUNT; i++)
		dspUpdate32(SOF_SSP_BASE + i * SOF_SSP_SIZE + SOF_SSP_SSC1, SOF_SSP_CBP_CFP, SOF_SSP_CBP_CFP);
}

/* ============================================================================ */
/* streams                                                                      */
/* ============================================================================ */

/*
 * linuxStreams=false: highest free capture/playback SDs (never used by VoodooHDA).
 * linuxStreams=true: exactly what Linux picks on a cold boot — first capture SD (ICCMAX) and
 * first playback SD (code loader), both tag 1. These belong to VoodooHDA, so they are only
 * borrowed while idle; VoodooHDA resets and fully reprograms an SD on every channel start.
 */
/* Linux's code loader / ICCMAX streams: SD(ISS) tag 1 and SD0 tag 1, borrowed while idle */
bool VoodooHDASof::pickStreams()
{
	int iss = mDev->mInStreamsSup, oss = mDev->mOutStreamsSup;

	if (iss < 2 || oss < 2) {
		SOFLOG("error: not enough streams (ISS %d OSS %d)", iss, oss);
		return false;
	}
	mIccmax.playback = false;
	mLoader.playback = true;
	mIccmax.index = 0;
	mIccmax.tag = 1;
	mLoader.index = iss;
	mLoader.tag = 1;
	mIccmax.sd = SOF_SD_OFFSET(mIccmax.index);
	mLoader.sd = SOF_SD_OFFSET(mLoader.index);

	for (int i = 0; i < mDev->mNumChannels; i++) {
		int sd = mDev->mChannels[i].off >> 5;
		if (sd != mIccmax.index && sd != mLoader.index)
			continue;
		UInt32 ctl = hda32(SOF_SD_OFFSET(sd));
		if (ctl & SOF_SD_CTL_DMA_START) {
			SOFLOG("error: SD%d (VoodooHDA channel %d) is running (ctl %08x), not borrowing it",
			       sd, i, (unsigned)ctl);
			mIccmax.index = mLoader.index = -1;
			return false;
		}
		SOFDBG("borrowing idle SD%d from VoodooHDA channel %d (ctl %08x)", sd, i, (unsigned)ctl);
	}
	SOFDBG("streams: code loader SD%d tag %d, ICCMAX SD%d tag %d", mLoader.index, mLoader.tag,
	       mIccmax.index, mIccmax.tag);
	return true;
}

/*
 * Physically contiguous, uncached DMA memory (same as VoodooHDADevice::allocateDmaMemory, so
 * freeDmaMemory() releases it), optionally below 4 GB. Verifies contiguity.
 */
DmaMemory *VoodooHDASof::allocDma(UInt32 size, const char *what)
{
	mach_vm_address_t mask = mLow4G ? 0xFFFFFF80ULL : ~0x7FULL;
	IOByteCount seg = 0;
	IOBufferMemoryDescriptor *md = IOBufferMemoryDescriptor::inTaskWithPhysicalMask(kernel_task,
		kIOMemoryPhysicallyContiguous | kIODirectionInOut | kIOMapInhibitCache, size, mask);

	if (!md)
		return NULL;
	if (md->prepare() != kIOReturnSuccess) {
		md->release();
		return NULL;
	}
	UInt64 phys = md->getPhysicalSegment(0, &seg, 0);
	if (!phys || seg < size) {
		SOFLOG("error: %s not contiguous (phys 0x%llx seg 0x%llx size 0x%x)", what,
		       (unsigned long long)phys, (unsigned long long)seg, (unsigned)size);
		md->complete();
		md->release();
		return NULL;
	}
	DmaMemory *d = new DmaMemory;
	d->description = what;
	d->md = md;
	d->size = size;
	d->physAddr = phys;
	d->virtAddr = reinterpret_cast<IOVirtualAddress>(md->getBytesNoCopy());
	bzero((void *)d->virtAddr, size);
	return d;
}

bool VoodooHDASof::streamAlloc(SofStream *s, UInt32 size, const char *what)
{
	s->size = size;
	s->frags = 0;
	s->buf = allocDma(size, what);
	s->bdl = allocDma(SOF_BDL_SIZE, "SOF BDL");
	if (!s->buf || !s->bdl) {
		SOFLOG("error: DMA alloc failed for %s (%u bytes)", what, (unsigned)size);
		streamFree(s);
		return false;
	}
	SOFDBG("%s: buf phys 0x%llx size 0x%x, bdl phys 0x%llx", what,
	       (unsigned long long)s->buf->physAddr, (unsigned)size, (unsigned long long)s->bdl->physAddr);
	return true;
}

void VoodooHDASof::streamFree(SofStream *s)
{
	if (s->buf) {
		sofFreeDma(s->buf);
		s->buf = NULL;
	}
	if (s->bdl) {
		sofFreeDma(s->bdl);
		s->bdl = NULL;
	}
}

/*
 * hda_dsp_stream_setup_bdl(): the buffer is physically contiguous; split it into
 * two equal periods exactly like Linux does for a single contiguous area ("periods: 2").
 * IOC per period only in the Linux-identical variant (no_ipc_position=1 -> ioc=1).
 */
int VoodooHDASof::streamSetupBdl(SofStream *s)
{
	SofBdlEntry *bdl = (SofBdlEntry *)s->bdl->virtAddr;
	UInt32 half = s->size / 2;

	for (int i = 0; i < 2; i++) {
		UInt64 addr = s->buf->physAddr + (UInt64)i * half;
		bdl[i].addrLo = (UInt32)addr;
		bdl[i].addrHi = (UInt32)(addr >> 32);
		bdl[i].size = (i == 1) ? s->size - half : half;
		bdl[i].ioc = mLinuxIntBits ? 1 : 0;
	}
	s->frags = 2;
	return s->frags;
}

/* hda_dsp_stream_reset() */
bool VoodooHDASof::streamReset(SofStream *s)
{
	int timeout;

	hdaUpdate32(s->sd, SOF_SD_CTL_SRST, SOF_SD_CTL_SRST);
	for (timeout = 300; timeout && !(hda32(s->sd) & SOF_SD_CTL_SRST); timeout--)
		IODelay(1);
	if (!timeout) {
		SOFLOG("error: SD%d reset enter timeout", s->index);
		return false;
	}
	hdaUpdate32(s->sd, SOF_SD_CTL_SRST, 0);
	IODelay(3);
	for (timeout = 300; timeout && (hda32(s->sd) & SOF_SD_CTL_SRST); timeout--)
		IODelay(1);
	if (!timeout) {
		SOFLOG("error: SD%d reset leave timeout", s->index);
		return false;
	}
	return true;
}

/* hda_cl_prepare() + hda_dsp_stream_hw_params() + hda_dsp_stream_spib_config(ENABLE) */
bool VoodooHDASof::loaderPrepare(const UInt8 *fw, UInt32 fwSize)
{
	SofStream *s = &mLoader;
	UInt32 mask = 1U << s->index, v;

	if (!streamAlloc(s, fwSize, "SOF code loader"))
		return false;
	memcpy((void *)s->buf->virtAddr, fw, fwSize);

	hdaUpdate32(mPpCap + SOF_PP_PPCTL, mask, mask);		/* decouple */
	hdaUpdate32(s->sd, SOF_SD_INT_MASK | SOF_SD_CTL_DMA_START, 0);
	if (!pollHda(s->sd, SOF_SD_CTL_DMA_START, 0, SOF_STREAM_RUN_TIMEOUT_US, &v)) {
		SOFLOG("error: SD%d DMA stop timeout (ctl %08x)", s->index, (unsigned)v);
		return false;
	}
	hdaW8(s->sd + SOF_SD_STS, SOF_SD_INT_MASK);
	if (!streamReset(s))
		return false;
	hdaW32(s->sd + SOF_SD_BDLPL, 0);
	hdaW32(s->sd + SOF_SD_BDLPU, 0);
	hdaUpdate32(s->sd, SOF_SD_INT_MASK | SOF_SD_CTL_DMA_START, 0);
	if (!pollHda(s->sd, SOF_SD_CTL_DMA_START, 0, SOF_STREAM_RUN_TIMEOUT_US, &v)) {
		SOFLOG("error: SD%d DMA stop timeout 2 (ctl %08x)", s->index, (unsigned)v);
		return false;
	}
	hdaW8(s->sd + SOF_SD_STS, SOF_SD_INT_MASK);

	streamSetupBdl(s);
	hdaUpdate32(s->sd, SOF_SD_CTL_TAG_MASK, (UInt32)s->tag << SOF_SD_CTL_TAG_SHIFT);
	hdaW32(s->sd + SOF_SD_CBL, s->size);
	hdaW16(s->sd + SOF_SD_FORMAT, SOF_CL_STREAM_FORMAT);
	hdaW16(s->sd + SOF_SD_LVI, (UInt16)(s->frags - 1));
	hdaW32(s->sd + SOF_SD_BDLPL, (UInt32)s->bdl->physAddr);
	hdaW32(s->sd + SOF_SD_BDLPU, (UInt32)(s->bdl->physAddr >> 32));
	/* SD interrupt enables only in the Linux-identical variant; INTCTL stays off either way */
	if (mLinuxIntBits)
		hdaUpdate32(s->sd, SOF_SD_INT_MASK, SOF_SD_INT_MASK);

	if (mSpbCap) {
		hdaUpdate32(mSpbCap + SOF_SPB_SPBFCCTL, mask, mask);
		hdaW32(mSpbCap + SOF_SPB_SPIB(s->index), s->size);
	}
	SOFDBG("code loader ready: SD%d ctl %08x cbl %08x lvi %04x bdl %08x:%08x fifos %04x",
	       s->index, (unsigned)hda32(s->sd), (unsigned)hda32(s->sd + SOF_SD_CBL),
	       (unsigned)hda16(s->sd + SOF_SD_LVI), (unsigned)hda32(s->sd + SOF_SD_BDLPU),
	       (unsigned)hda32(s->sd + SOF_SD_BDLPL), (unsigned)hda16(s->sd + SOF_SD_FIFOSIZE));
	return true;
}

/* hda_cl_trigger(): start = DMA run only (no interrupts); stop = hda_dsp_stream_trigger(STOP) */
bool VoodooHDASof::loaderTrigger(bool start)
{
	SofStream *s = &mLoader;
	UInt32 v;

	if (start) {
		UInt32 bits = SOF_SD_CTL_DMA_START | (mLinuxIntBits ? SOF_SD_INT_MASK : 0);
		hdaUpdate32(s->sd, bits, bits);
		return true;
	}
	hdaUpdate32(s->sd, SOF_SD_CTL_DMA_START | SOF_SD_INT_MASK, 0);
	if (!pollHda(s->sd, SOF_SD_CTL_DMA_START, 0, SOF_STREAM_RUN_TIMEOUT_US, &v)) {
		SOFLOG("error: code loader DMA stop timeout (ctl %08x)", (unsigned)v);
		return false;
	}
	hdaW8(s->sd + SOF_SD_STS, SOF_SD_INT_MASK);
	return true;
}

/* hda_cl_cleanup() for the playback loader stream */
void VoodooHDASof::loaderCleanup()
{
	SofStream *s = &mLoader;

	if (s->index < 0 || !s->buf)
		return;
	if (hda32(s->sd) & SOF_SD_CTL_DMA_START)
		loaderTrigger(false);
	if (mSpbCap) {
		hdaUpdate32(mSpbCap + SOF_SPB_SPBFCCTL, 1U << s->index, 0);
		hdaW32(mSpbCap + SOF_SPB_SPIB(s->index), 0);
	}
	hdaW32(s->sd + SOF_SD_BDLPL, 0);
	hdaW32(s->sd + SOF_SD_BDLPU, 0);
	hdaW32(s->sd, 0);
	hdaUpdate32(mPpCap + SOF_PP_PPCTL, 1U << s->index, 0);	/* re-couple: leave SD as found */
	streamFree(s);
}

/* hda_dsp_iccmax_stream_hw_params(): 4 KB capture stream running during FW boot */
bool VoodooHDASof::iccmaxStart()
{
	SofStream *s = &mIccmax;
	UInt32 mask = 1U << s->index;

	if (!streamAlloc(s, 4096, "SOF ICCMAX"))
		return false;
	hdaW32(s->sd + SOF_SD_BDLPL, 0);
	hdaW32(s->sd + SOF_SD_BDLPU, 0);
	streamSetupBdl(s);
	hdaW32(s->sd + SOF_SD_BDLPL, (UInt32)s->bdl->physAddr);
	hdaW32(s->sd + SOF_SD_BDLPU, (UInt32)(s->bdl->physAddr >> 32));
	hdaW32(s->sd + SOF_SD_CBL, s->size);
	hdaW16(s->sd + SOF_SD_LVI, (UInt16)(s->frags - 1));
	hdaUpdate32(mPpCap + SOF_PP_PPCTL, mask, mask);
	/* snd_sof_dsp_update8(LTRP, GB_MASK, 95): the value is masked, as in Linux (95 & 0x3F) */
	hdaW8(SOF_VS_LTRP, (UInt8)((hda8(SOF_VS_LTRP) & ~SOF_VS_LTRP_GB_MASK) |
				   (SOF_LTRP_GB_VALUE_US & SOF_VS_LTRP_GB_MASK)));
	hdaUpdate32(s->sd, SOF_SD_CTL_DMA_START, SOF_SD_CTL_DMA_START);
	SOFDBG("ICCMAX started: SD%d ctl %08x", s->index, (unsigned)hda32(s->sd));
	return true;
}

/* hda_cl_cleanup() for the capture ICCMAX stream + LTRP guardband restore */
void VoodooHDASof::iccmaxCleanup()
{
	SofStream *s = &mIccmax;
	UInt32 v;

	if (s->index < 0 || !s->buf)
		return;
	hdaUpdate32(s->sd, SOF_SD_CTL_DMA_START, 0);
	pollHda(s->sd, SOF_SD_CTL_DMA_START, 0, SOF_STREAM_RUN_TIMEOUT_US, &v);
	hdaW32(s->sd + SOF_SD_BDLPL, 0);
	hdaW32(s->sd + SOF_SD_BDLPU, 0);
	hdaW32(s->sd, 0);
	hdaUpdate32(mPpCap + SOF_PP_PPCTL, 1U << s->index, 0);
	hdaW8(SOF_VS_LTRP, mSavedLtrp);	/* restore the whole original byte */
	streamFree(s);
}

/* ============================================================================ */
/* boot                                                                         */
/* ============================================================================ */

/* cl_dsp_init() (non-IMR) */
bool VoodooHDASof::clDspInit(int tag)
{
	UInt32 v;

	if (!corePowerUp(SOF_CORE0))
		goto err;
	sspSetConsumer();

	/* ROM_CONTROL: purge FW, DMA id = tag - 1 */
	dspW32(SOF_CNL_HIPCIDR, SOF_IPC_BUSY | SOF_ROM_IPC_CONTROL | SOF_ROM_IPC_PURGE_FW |
				((UInt32)(tag - 1) << 9));

	if (!coreRun(SOF_CORE0))
		goto err;

	if (!pollDsp(SOF_CNL_HIPCIDA, SOF_IPC_DONE, SOF_IPC_DONE, SOF_INIT_TIMEOUT_US, &v)) {
		SOFLOG("error: timeout for ROM IPC done (HIPCIDA %08x)", (unsigned)v);
		goto err;
	}
	dspUpdate32(SOF_CNL_HIPCIDA, SOF_IPC_DONE, SOF_IPC_DONE);	/* forced W1 */
	/* (step 6, IPC interrupt enable, intentionally skipped: polled) */

	if (!pollDsp(SOF_SRAM_ROM_STATUS, 0xFFFFFFU, SOF_FSR_INIT_DONE, SOF_ROM_INIT_TIMEOUT_US, &v)) {
		SOFLOG("error: ROM init timeout, ROM_STATUS %08x ROM_ERROR %08x", (unsigned)v,
		       (unsigned)dsp32(SOF_SRAM_ROM_ERROR));
		goto err;
	}
	SOFDBG("ROM init done: ROM_STATUS %08x", (unsigned)v);
	return true;

err:
	dumpState("cl_dsp_init failed");
	coreResetPowerDown(SOF_CORE0);
	return false;
}

void VoodooHDASof::restoreDevc()
{
	if (!mDevcChanged)
		return;
	mPci->configWrite16(SOF_PCI_DEVC, mSavedDevc);
	mDevcChanged = false;
	SOFDBG("DEVC restored to VoodooHDA value %04x", (unsigned)mPci->configRead16(SOF_PCI_DEVC));
}

void VoodooHDASof::abortBoot(const char *why)
{
	SOFLOG("boot aborted: %s", why);
	mLow4G = false;
	restoreDevc();
	if (mDspPowered)
		coreResetPowerDown(SOF_CORE0);
	loaderCleanup();
	iccmaxCleanup();
	if (mGatingDisabled)
		clockPowerGating(true);
}

/* Poll for the IPC3 FW_READY doorbell, read sof_ipc_fw_ready, ack (cnl_ipc_host_done). */
bool VoodooHDASof::waitFwReady()
{
	UInt32 tdr, tdd, words[sizeof(SofIpcFwReady) / 4];
	SofIpcFwReady *r = (SofIpcFwReady *)words;
	char tag[7];

	if (!pollDsp(SOF_CNL_HIPCTDR, SOF_IPC_BUSY, SOF_IPC_BUSY, SOF_BOOT_TIMEOUT_US, &tdr)) {
		SOFLOG("error: no FW_READY (HIPCTDR %08x, ROM_STATUS %08x)", (unsigned)tdr,
		       (unsigned)dsp32(SOF_SRAM_ROM_STATUS));
		return false;
	}
	tdd = dsp32(SOF_CNL_HIPCTDD);
	SOFDBG("ipc rx: %08x ext %08x", (unsigned)(tdr & SOF_IPC_MSG_MASK), (unsigned)(tdd & SOF_IPC_MSG_MASK));
	if ((tdr & SOF_IPC_PANIC_MAGIC_MASK) == SOF_IPC_PANIC_MAGIC) {
		SOFLOG("error: DSP panic, code %08x", (unsigned)(tdd & SOF_IPC_MSG_MASK));
		return false;
	}

	for (size_t i = 0; i < sizeof words / sizeof words[0]; i++)
		words[i] = dsp32(SOF_DSP_MBOX_UPLINK_OFFSET + (UInt32)i * 4);

	/* ipc3_fw_ready(): the ext data (mailbox windows) is parsed before the message is acked */
	if (mStep >= kSofStepIpc)
		parseExtData();		/* failure logged there; start() then skips IPC */

	/* cnl_ipc_host_done(): clear BUSY (write 1), then signal DONE */
	dspUpdate32(SOF_CNL_HIPCTDR, SOF_IPC_BUSY, SOF_IPC_BUSY);
	dspUpdate32(SOF_CNL_HIPCTDA, SOF_IPC_DONE, SOF_IPC_DONE);

	if ((tdr & SOF_IPC_MSG_MASK) != SOF_IPC_FW_READY || r->hdrCmd != SOF_IPC_FW_READY) {
		SOFLOG("error: unexpected first message (doorbell %08x, mailbox cmd %08x size %u)",
		       (unsigned)tdr, (unsigned)r->hdrCmd, (unsigned)r->hdrSize);
		return false;
	}
	memcpy(tag, r->version.tag, 6);
	tag[6] = 0;
	SOFLOG("FW_READY: version %u.%u.%u build %u tag '%s' ABI %u:%u:%u",
	       r->version.major, r->version.minor, r->version.micro, r->version.build, tag,
	       (unsigned)((r->version.abiVersion >> 24) & 0xFF), (unsigned)((r->version.abiVersion >> 12) & 0xFFF),
	       (unsigned)(r->version.abiVersion & 0xFFF));
	SOFDBG("FW_READY: dspbox 0x%x/%u hostbox 0x%x/%u flags 0x%llx",
	       (unsigned)r->dspboxOffset, (unsigned)r->dspboxSize, (unsigned)r->hostboxOffset,
	       (unsigned)r->hostboxSize, (unsigned long long)r->flags);
	if (r->version.abiVersion != mProfile->fw->abi) {
		SOFLOG("error: firmware ABI %u:%u:%u, profile %s expects %u:%u:%u; not using it",
		       (unsigned)((r->version.abiVersion >> 24) & 0xFF), (unsigned)((r->version.abiVersion >> 12) & 0xFFF),
		       (unsigned)(r->version.abiVersion & 0xFFF), mProfile->id, (unsigned)((mProfile->fw->abi >> 24) & 0xFF),
		       (unsigned)((mProfile->fw->abi >> 12) & 0xFFF), (unsigned)(mProfile->fw->abi & 0xFFF));
		setLastError("firmware ABI mismatch");
		return false;
	}
	return true;
}

/*
 * Wait for FW_ENTERED while the code loader DMA runs, logging every change of ROM status,
 * SD status and the host DMA position (PPHC). Gives up early when the ROM halts.
 */
bool VoodooHDASof::traceCopy(UInt32 *lastFsr)
{
	UInt32 pphc = mPpCap + 0x10 + 0x10 * (UInt32)mLoader.index;
	UInt32 fsr = 0, prevFsr = 0xFFFFFFFFU, prevSts = 0xFFFFFFFFU, prevLdp = 0xFFFFFFFFU;
	uint64_t t0, t, ns;
	int lines = 0;
	bool ok = false;

	clock_get_uptime(&t0);
	for (;;) {
		fsr = dsp32(SOF_SRAM_ROM_STATUS);
		UInt32 sts = hda8(mLoader.sd + SOF_SD_STS);
		UInt32 ldp = hda32(pphc + 0x8);
		clock_get_uptime(&t);
		absolutetime_to_nanoseconds(t - t0, &ns);
		UInt32 us = (UInt32)(ns / 1000);

		bool changed = fsr != prevFsr || sts != prevSts;
		bool ldpMoved = ldp != prevLdp && (us < 2000 || (ldp >> 15) != (prevLdp >> 15));
		if (mDbg && (changed || ldpMoved) && lines < 60) {
			SOFLOG("  +%6u us: ROM %08x err %08x | SD%d sts %02x ctl %08x | PPHC llp %08x ldp %08x | SPIB %08x",
			       (unsigned)us, (unsigned)fsr, (unsigned)dsp32(SOF_SRAM_ROM_ERROR), mLoader.index,
			       (unsigned)sts, (unsigned)hda32(mLoader.sd), (unsigned)hda32(pphc),
			       (unsigned)ldp, mSpbCap ? (unsigned)hda32(mSpbCap + SOF_SPB_SPIB(mLoader.index)) : 0U);
			lines++;
		}
		prevFsr = fsr;
		prevSts = sts;
		prevLdp = ldp;

		if (SOF_FSR_STATE(fsr) == SOF_FSR_FW_ENTERED) {
			ok = true;
			break;
		}
		if (fsr & 0x80000000U) {	/* FSR_HALTED */
			SOFLOG("  ROM halted after %u us", (unsigned)us);
			break;
		}
		if (us >= SOF_BASEFW_TIMEOUT_US) {
			SOFLOG("  timeout after %u us", (unsigned)us);
			break;
		}
		if (us < 200000)
			IODelay(50);
		else
			IOSleep(1);
	}
	if (lastFsr)
		*lastFsr = fsr;
	return ok;
}

/* hda_dsp_cl_boot_firmware_iccmax() + wait for FW_READY + post_fw_run */
bool VoodooHDASof::bootFirmware()
{
	const UInt8 *fw = mProfile->fw->data;
	UInt32 fwSize = *mProfile->fw->size, payload = 0, v = 0;
	int attempt;

	/* ext manifest: payload starts after it (sof_ipc3_fw_parse_ext_man) */
	if (fwSize > 16 && *(const UInt32 *)fw == SOF_EXT_MAN_MAGIC)
		payload = *(const UInt32 *)(fw + 4);
	if (!payload || payload >= fwSize || (payload & 3)) {
		SOFLOG("error: bad firmware image (size %u, ext manifest %u)", (unsigned)fwSize, (unsigned)payload);
		return false;
	}
	SOFDBG("firmware: %u bytes, ext manifest %u, code loader payload %u bytes",
	       (unsigned)fwSize, (unsigned)payload, (unsigned)(fwSize - payload));

	if (!mPpCap) {
		SOFLOG("error: no PP capability");
		return false;
	}
	/*
	 * Core 0 can still be powered when the last session did not shut the DSP down (panic, forced
	 * power-off, a warm reset that left the PCH audio function as it was). Reset and power it
	 * down first, then boot as usual, instead of giving up.
	 */
	if (dsp32(SOF_DSP_REG_ADSPCS) & SOF_ADSPCS_CPA(SOF_CORE0)) {
		SOFLOG("note: core 0 already powered (ADSPCS %08x), resetting it first",
		       (unsigned)dsp32(SOF_DSP_REG_ADSPCS));
		coreResetPowerDown(SOF_CORE0);
		if (dsp32(SOF_DSP_REG_ADSPCS) & SOF_ADSPCS_CPA(SOF_CORE0)) {
			SOFLOG("error: core 0 does not power down (ADSPCS %08x)", (unsigned)dsp32(SOF_DSP_REG_ADSPCS));
			return false;
		}
	}

	/*
	 * VoodooHDA clears 0x44[2:0] ("TCSEL -> TC0"), but on SKL+ 0x44 is PGCTL (Linux sets
	 * AZX_DCAPS_NO_TCSEL there and SOF never writes it). Give the DSP the firmware's value back.
	 */
	if (mDev->mOrigPciCfgValid) {
		UInt32 fw44 = mDev->mOrigPciCfg[SOF_PCI_PGCTL / 4], now44 = mPci->configRead32(SOF_PCI_PGCTL);
		if (fw44 != now44) {
			mPci->configWrite32(SOF_PCI_PGCTL, fw44);
			SOFDBG("PGCTL restored to firmware value: %08x -> %08x (reads %08x)", (unsigned)now44,
			       (unsigned)fw44, (unsigned)mPci->configRead32(SOF_PCI_PGCTL));
		} else {
			SOFDBG("PGCTL unchanged by VoodooHDA (%08x)", (unsigned)now44);
		}
	}

	/*
	 * VoodooHDA clears DEVC (0x78) bit 11 NSNPEN to force snooped DMA. With NSNPEN=0 the ROM
	 * pulls the first 32 KB and halts after the manifests (ROM_STATUS 80000003). The firmware
	 * usually hands over NSNPEN=1 (Linux leaves it), but not always: on 2026-11-26 the same
	 * machine started handing over 0. So set NSNPEN=1 for the boot window regardless of the
	 * firmware value; VoodooHDA's value is put back in restoreDevc().
	 */
	mSavedDevc = mPci->configRead16(SOF_PCI_DEVC);
	mDevcChanged = false;
	{
		UInt16 want = (UInt16)(mSavedDevc | SOF_PCI_DEVC_NSNPEN);
		if (mDev->mOrigPciCfgValid && !(mDev->mOrigPciCfg[SOF_PCI_DEVC / 4] & SOF_PCI_DEVC_NSNPEN))
			SOFLOG("note: firmware left DEVC NSNPEN=0 (%04x), forcing 1 for the DSP boot",
			       (unsigned)(UInt16)mDev->mOrigPciCfg[SOF_PCI_DEVC / 4]);
		if (want != mSavedDevc) {
			mPci->configWrite16(SOF_PCI_DEVC, want);
			mDevcChanged = true;
			SOFDBG("DEVC NSNPEN set for DSP boot: %04x -> %04x", (unsigned)mSavedDevc,
			       (unsigned)mPci->configRead16(SOF_PCI_DEVC));
		}
	}

	/* pre_fw_run */
	clockPowerGating(false);
	mSavedLtrp = hda8(SOF_VS_LTRP);

	/*
	 * Linux's exact streams (loader SD(ISS) tag 1, ICCMAX SD0 tag 1) with Linux's SD int enables
	 * and BDL IOC. d5 showed other streams make the ROM halt after loading the manifests.
	 */
	/*
	 * Code loader + ICCMAX buffers and BDLs below 4 GB: with them at ~31 GB the ROM read the first
	 * 32 KB (manifest) and halted (80000003) on every attempt (2026-11-26); the DMIC buffer has
	 * always been below 4 GB.
	 */
	/*
	 * Stale IPC bits from the last session or a broken IPC (warm reset, recovery): a leftover
	 * HIPCIDA.DONE would end clDspInit's wait for the ROM's answer at once, a leftover
	 * HIPCTDR.BUSY would be read as FW_READY. Clear them (both write-1-to-clear); no-ops when clean.
	 */
	if (dsp32(SOF_CNL_HIPCIDA) & SOF_IPC_DONE)
		dspUpdate32(SOF_CNL_HIPCIDA, SOF_IPC_DONE, SOF_IPC_DONE);
	if (dsp32(SOF_CNL_HIPCTDR) & SOF_IPC_BUSY)
		dspUpdate32(SOF_CNL_HIPCTDR, SOF_IPC_BUSY, SOF_IPC_BUSY);

	mLow4G = true;
	mLinuxIntBits = true;
	bool entered = false, stopped = false;
	for (int dl = 1; dl <= SOF_FW_DOWNLOAD_ATTEMPTS && !entered; dl++) {
		if (dl > 1) {
			/* the ROM halted: core 0 off, streams back to idle, then the whole load again */
			coreResetPowerDown(SOF_CORE0);
			loaderCleanup();
			iccmaxCleanup();
			IOSleep(SOF_FW_RETRY_DELAY_MS);
			SOFLOG("firmware download: attempt %d of %d", dl, SOF_FW_DOWNLOAD_ATTEMPTS);
		}
		if (!pickStreams()) {
			abortBoot("no streams");
			return false;
		}
		if (!iccmaxStart()) {			/* ICCMAX workaround stream */
			abortBoot("ICCMAX stream");
			return false;
		}
		if (!loaderPrepare(fw + payload, fwSize - payload)) {
			abortBoot("code loader stream");
			return false;
		}

		for (attempt = 1; attempt <= SOF_FW_BOOT_ATTEMPTS; attempt++) {
			SOFDBG("core 0 / ROM init, attempt %d", attempt);
			if (clDspInit(mLoader.tag))
				break;
		}
		if (attempt > SOF_FW_BOOT_ATTEMPTS) {
			abortBoot("ROM init failed");
			return false;
		}

		if (mStep < kSofStepFw) {
			SOFLOG("step %u reached (ROM init OK), powering DSP down again", (unsigned)mStep);
			dumpState("ROM init");
			abortBoot("voodoosofstep");
			dumpState("after power down");
			return true;
		}

		/* hda_cl_copy_fw() */
		SOFDBG("code loader DMA starting");
		loaderTrigger(true);
		entered = traceCopy(&v);
		stopped = loaderTrigger(false);
		if (!entered) {
			SOFLOG("error: no FW_ENTERED, ROM_STATUS %08x ROM_ERROR %08x (attempt %d)", (unsigned)v,
			       (unsigned)dsp32(SOF_SRAM_ROM_ERROR), dl);
			if (dl == 1 || mDbg)
				dumpState("FW download failed");
		}
	}
	mLow4G = false;
	if (!entered) {
		abortBoot("firmware download");
		return false;
	}
	SOFDBG("FW_ENTERED: ROM_STATUS %08x, DMA %s", (unsigned)v, stopped ? "stopped" : "stop FAILED");
	if (!stopped)
		SOFLOG("warning: code loader DMA did not stop");

	loaderCleanup();
	iccmaxCleanup();

	if (!waitFwReady()) {
		dumpState("FW_READY failed");
		abortBoot("FW_READY");
		return false;
	}
	mFwReady = true;

	/* post_fw_run */
	clockPowerGating(true);
	restoreDevc();
	SOFLOG("firmware boot complete");
	if (mDbg)
		dumpState("FW_READY");
	return true;
}

/* stop path: reset + power down core 0, as on a failed boot */
void VoodooHDASof::powerDownDsp()
{
	if (!mDsp)
		return;
	if (mFwReady && !mIpcBroken)
		ensureD0();				/* marks IPC broken if the DSP does not wake */
	if (mFwReady && mDspBoxSize && !mIpcBroken) {
		dmicStop();
		teardownTopology();
	} else {
		/* no IPC: the DSP is powered down below anyway */
		dmicHwStop();
		mCapturing = mPcmParams = mTopology = false;
		leaveD0i3Hw();
	}
	loaderCleanup();
	iccmaxCleanup();
	if (mDspPowered || mFwReady) {
		coreResetPowerDown(SOF_CORE0);
		mFwReady = false;
	}
	if (mGatingDisabled)
		clockPowerGating(true);
}

/* ============================================================================ */
/* M3: IPC3                                                                     */
/* ============================================================================ */

void VoodooHDASof::mboxWrite(UInt32 off, const void *buf, UInt32 len)
{
	const UInt8 *b = (const UInt8 *)buf;
	for (UInt32 i = 0; i < len; i += 4) {
		UInt32 w = 0;
		memcpy(&w, b + i, (len - i) >= 4 ? 4 : len - i);
		dspW32(off + i, w);
	}
}

void VoodooHDASof::mboxRead(UInt32 off, void *buf, UInt32 len)
{
	UInt8 *b = (UInt8 *)buf;
	for (UInt32 i = 0; i < len; i += 4) {
		UInt32 w = dsp32(off + i);
		memcpy(b + i, &w, (len - i) >= 4 ? 4 : len - i);
	}
}

/* ipc3_fw_parse_ext_data() + ipc3_get_windows(): find host_box / dsp_box */
/*
 * sof_ipc3_fw_parse_ext_man(): SOF 2.x carries the window list in the firmware file's
 * extended manifest (element SOF_EXT_MAN_ELEM_WINDOW), not in the FW_READY mailbox.
 */
bool VoodooHDASof::parseExtManWindows()
{
	const UInt8 *fw = mProfile->fw->data;
	UInt32 full = *(const UInt32 *)(fw + 4), hsz = *(const UInt32 *)(fw + 8);

	if (*(const UInt32 *)fw != SOF_EXT_MAN_MAGIC || full > *mProfile->fw->size || hsz < 16 || hsz >= full)
		return false;
	for (UInt32 off = hsz; off + 8 <= full; ) {
		UInt32 type = *(const UInt32 *)(fw + off), size = *(const UInt32 *)(fw + off + 4);
		if (size < 8 || off + size > full)
			break;
		if (type == SOF_EXT_MAN_ELEM_WINDOW && size >= 8 + 16) {
			const UInt8 *w = fw + off + 8;		/* struct sof_ipc_window */
			UInt32 num = *(const UInt32 *)(w + 12);
			SOFDBG("ext manifest: %u windows", (unsigned)num);
			for (UInt32 i = 0; i < num && i < 16 && 8 + 16 + (i + 1) * 24 <= size; i++) {
				const UInt32 *e = (const UInt32 *)(w + 16 + i * 24);	/* hdr, type, id, flags, size, offset */
				UInt32 where = SOF_SRAM_WINDOW_OFFSET(e[2]) + e[5];
				SOFDBG("  window: type %u id %u size 0x%x offset 0x%x -> BAR4 0x%x", (unsigned)e[1],
				       (unsigned)e[2], (unsigned)e[4], (unsigned)e[5], (unsigned)where);
				if (e[1] == SOF_IPC_REGION_DOWNBOX) { mHostBox = where; mHostBoxSize = e[4]; }
				if (e[1] == SOF_IPC_REGION_UPBOX)   { mDspBox = where;  mDspBoxSize = e[4]; }
			}
		}
		off += size;
	}
	if (!mHostBoxSize || !mDspBoxSize || mHostBox + mHostBoxSize > mDspLen || mDspBox + mDspBoxSize > mDspLen) {
		mHostBoxSize = mDspBoxSize = 0;
		return false;
	}
	SOFDBG("mailbox (ext manifest): host_box 0x%x (0x%x), dsp_box 0x%x (0x%x)", (unsigned)mHostBox,
	       (unsigned)mHostBoxSize, (unsigned)mDspBox, (unsigned)mDspBoxSize);
	return true;
}

bool VoodooHDASof::parseExtData()
{
	if (parseExtManWindows())
		return true;
	if (parseExtDataAt(SOF_DSP_MBOX_UPLINK_OFFSET + (UInt32)sizeof(SofIpcFwReady)))
		return true;

	SOFLOG("error: no mailbox windows (ext manifest / fw_ready ext data)");
	return false;
}

bool VoodooHDASof::parseExtDataAt(UInt32 off)
{
	UInt32 hdr[3];

	for (int n = 0; n < 16; n++) {
		mboxRead(off, hdr, sizeof hdr);		/* size, cmd, type */
		if (hdr[1] != SOF_IPC_FW_READY || hdr[0] < 12 || hdr[0] > 4096)
			break;
		SOFDBG("ext data: type %u size %u", (unsigned)hdr[2], (unsigned)hdr[0]);
		if (hdr[2] == SOF_IPC_EXT_WINDOW) {
			UInt32 num = dsp32(off + 12);
			for (UInt32 i = 0; i < num && i < 16 && 16 + (i + 1) * 24 <= hdr[0]; i++) {
				UInt32 e[6];	/* hdr.size, type, id, flags, size, offset */
				mboxRead(off + 16 + i * 24, e, sizeof e);
				UInt32 where = SOF_SRAM_WINDOW_OFFSET(e[2]) + e[5];
				SOFDBG("  window: type %u id %u flags %x size 0x%x offset 0x%x -> BAR4 0x%x",
				       (unsigned)e[1], (unsigned)e[2], (unsigned)e[3], (unsigned)e[4], (unsigned)e[5],
				       (unsigned)where);
				if (e[1] == SOF_IPC_REGION_DOWNBOX) { mHostBox = where; mHostBoxSize = e[4]; }
				if (e[1] == SOF_IPC_REGION_UPBOX)   { mDspBox = where;  mDspBoxSize = e[4]; }
			}
		}
		off += hdr[0];
	}
	if (!mHostBoxSize || !mDspBoxSize || mHostBox + mHostBoxSize > mDspLen || mDspBox + mDspBoxSize > mDspLen) {
		SOFLOG("error: no usable mailbox (host 0x%x/0x%x dsp 0x%x/0x%x)", (unsigned)mHostBox,
		       (unsigned)mHostBoxSize, (unsigned)mDspBox, (unsigned)mDspBoxSize);
		return false;
	}
	SOFDBG("mailbox: host_box 0x%x (0x%x), dsp_box 0x%x (0x%x)", (unsigned)mHostBox, (unsigned)mHostBoxSize,
	       (unsigned)mDspBox, (unsigned)mDspBoxSize);
	return true;
}

/* DSP-initiated message (HIPCTDR BUSY): log it and ack (cnl_ipc_host_done) */
void VoodooHDASof::serviceNotification()
{
	UInt32 tdr = dsp32(SOF_CNL_HIPCTDR);

	if (!(tdr & SOF_IPC_BUSY))
		return;
	UInt32 tdd = dsp32(SOF_CNL_HIPCTDD);
	UInt32 hdr[2] = { 0, 0 };
	if (mDspBoxSize)
		mboxRead(mDspBox, hdr, sizeof hdr);
	if ((tdr & SOF_IPC_PANIC_MAGIC_MASK) == SOF_IPC_PANIC_MAGIC)
		SOFLOG("error: DSP PANIC doorbell %08x code %08x", (unsigned)tdr, (unsigned)tdd);
	else if (mNotifyCount < 20)
		SOFLOG("notification: doorbell %08x ext %08x, msg cmd %08x size %u", (unsigned)tdr, (unsigned)tdd,
		       (unsigned)hdr[1], (unsigned)hdr[0]);
	mNotifyCount++;
	dspUpdate32(SOF_CNL_HIPCTDR, SOF_IPC_BUSY, SOF_IPC_BUSY);
	dspUpdate32(SOF_CNL_HIPCTDA, SOF_IPC_DONE, SOF_IPC_DONE);
}

/*
 * cnl_ipc_send_msg() (mailbox path) + polled reply (hda_dsp_ipc_get_reply, cnl_ipc_dsp_done).
 * size includes the 8-byte header; payload is size-8 bytes.
 */
bool VoodooHDASof::ipcTx(UInt32 cmd, const UInt8 *payload, UInt32 size, void *reply, UInt32 replyMax)
{
	UInt32 msg[SOF_IPC_MSG_MAX_SIZE / 4];
	UInt32 rep[SOF_IPC_MSG_MAX_SIZE / 4];
	UInt32 v, waited = 0;

	if (mIpcBroken)
		return false;
	if (size < 8 || size > sizeof msg || size > mHostBoxSize) {
		SOFLOG("error: ipc %08x bad size %u", (unsigned)cmd, (unsigned)size);
		return false;
	}
	if (!ensureD0())
		return false;
	if (dsp32(SOF_CNL_HIPCIDR) & SOF_IPC_BUSY)	/* Linux does not check this; just note it */
		SOFLOG("warning: ipc %08x: HIPCIDR still busy (%08x)", (unsigned)cmd, (unsigned)dsp32(SOF_CNL_HIPCIDR));
	bzero(msg, sizeof msg);
	msg[0] = size;
	msg[1] = cmd;
	if (size > 8)
		memcpy(&msg[2], payload, size - 8);
	mboxWrite(mHostBox, msg, (size + 3) & ~3U);
	dspW32(SOF_CNL_HIPCIDR, SOF_IPC_BUSY);

	for (;;) {
		v = dsp32(SOF_CNL_HIPCIDA);
		if (v & SOF_IPC_DONE)
			break;
		serviceNotification();
		if (waited >= SOF_IPC_TIMEOUT_US) {
			SOFLOG("error: ipc %08x timeout (IDR %08x IDA %08x TDR %08x)", (unsigned)cmd,
			       (unsigned)dsp32(SOF_CNL_HIPCIDR), (unsigned)v, (unsigned)dsp32(SOF_CNL_HIPCTDR));
			/* a late reply would be taken for the next message's: stop talking to the DSP */
			mIpcTimeouts++;
			markIpcBroken("IPC timeout");
			return false;
		}
		if (waited < 2000) { IODelay(20); waited += 20; } else { IOSleep(1); waited += 1000; }
	}

	UInt32 rsize = dsp32(mDspBox);
	if (rsize < 12 || rsize > sizeof rep || rsize > mDspBoxSize)
		rsize = 12;
	mboxRead(mDspBox, rep, rsize);
	dspUpdate32(SOF_CNL_HIPCIDA, SOF_IPC_DONE, SOF_IPC_DONE);	/* cnl_ipc_dsp_done */
	if (reply && replyMax)
		memcpy(reply, rep, rsize < replyMax ? rsize : replyMax);

	SInt32 err = (SInt32)rep[2];
	if (err) {
		mIpcErrors++;
		setLastError("ipc %08x: DSP error %d", (unsigned)cmd, (int)err);
	}
	if (mDbg || err)
		SOFLOG("ipc %08x (%u B) -> reply cmd %08x size %u error %d (%u us)", (unsigned)cmd, (unsigned)size,
		       (unsigned)rep[1], (unsigned)rep[0], (int)err, (unsigned)waited);
	return err == 0;
}

bool VoodooHDASof::replayOne(UInt32 idx, const UInt8 *payloadOverride)
{
	const SofTopologyDesc *t = mProfile->topo;
	if (idx >= t->count)
		return false;
	const SofReplayMsg *m = &t->msgs[idx];
	bool ok = ipcTx(m->cmd, payloadOverride ? payloadOverride : m->payload, m->size, NULL, 0);
	if (mDbg || !ok)
		SOFLOG("  #%02u %-13s %08x %3u B: %s", (unsigned)idx, m->name, (unsigned)m->cmd, (unsigned)m->size, ok ? "ok" : "FAILED");
	return ok;
}

/* one operation of the topology, in order; stops at the first failure */
bool VoodooHDASof::replay(SofSpan span)
{
	for (UInt32 i = 0; i < span.count; i++)
		if (!replayOne(span.first + i))
			return false;
	return true;
}

/* VoodooHDASofLogic.h sends through this */
struct SofReplayIo {
	VoodooHDASof *s;
	bool send(UInt32 idx) { return s->replayOne(idx); }
};

/* the topology's init, counting what the DSP acknowledged: a partial init is freed exactly */
bool VoodooHDASof::replayInit()
{
	SofReplayIo io = { this };
	mTopology = true;
	return sofTopologyInit(io, mProfile->topo->init.first, mProfile->topo->init.count, &mInitDone);
}

/* free the DMIC pipeline: the topology's teardown operation (COMP_FREE/BUFFER_FREE/PIPE_FREE) */
void VoodooHDASof::teardownTopology()
{
	if (!mTopology)
		return;
	const SofTopologyDesc *t = mProfile->topo;
	const SofSpan &d = t->teardown;
	SofReplayIo io = { this };
	SOFDBG("freeing topology (#%u-%u, init got %u of %u)", (unsigned)d.first, (unsigned)(d.first + d.count - 1),
	       (unsigned)mInitDone, (unsigned)t->init.count);
	/* only what init created: freeing a resource the DSP never had would only make it complain */
	UInt32 skipped = sofTopologyTeardown(io, t->creator, t->init.first, mInitDone, d.first, d.count);
	if (skipped)
		SOFLOG("topology freed partially: %u of %u frees skipped (init stopped after %u messages)",
		       (unsigned)skipped, (unsigned)d.count, (unsigned)mInitDone);
	mTopology = false;
	mInitDone = 0;
}

/*
 * Q8.16 linear gain per "Capture Volume" step: round(65536 * 10^((step - 50) / 20)), step 0 = mute
 * (Linux set_up_volume_table() with the topology TLV: min -50 dB, step 1 dB, mute).
 */
static const UInt32 kSofVolGain[SOF_VOL_STEPS + 1] = {
	0x0, 0xe9, 0x105, 0x125, 0x148, 0x171, 0x19e, 0x1d0, 0x209, 0x248, 0x28f, 0x2df, 0x339, 0x39e,
	0x40f, 0x48d, 0x51c, 0x5bb, 0x66e, 0x737, 0x818, 0x915, 0xa31, 0xb6f, 0xcd5, 0xe65, 0x1027, 0x1220,
	0x1456, 0x16d1, 0x199a, 0x1cb9, 0x203a, 0x2429, 0x2893, 0x2d86, 0x3314, 0x3950, 0x404e, 0x4827,
	0x50f4, 0x5ad5, 0x65ea, 0x725a, 0x804e, 0x8ff6, 0xa186, 0xb53c, 0xcb59, 0xe429, 0x10000, 0x11f3d,
	0x14249, 0x1699c, 0x195bc, 0x1c73d, 0x1feca, 0x23d1d, 0x2830b, 0x2d182, 0x3298b, 0x38c53, 0x3fb28,
	0x47783, 0x5030a, 0x59f98, 0x64f40, 0x71457, 0x7f17b, 0x8e99a, 0xa0000
};

/* SET_VALUE on the volume component: replay message with both channel values replaced. Caller holds mLock. */
bool VoodooHDASof::sendCtrl(UInt32 replayIdx, UInt32 value, const char *what)
{
	const SofTopologyDesc *t = mProfile->topo;
	UInt8 pl[SOF_IPC_MSG_MAX_SIZE];

	if (!mDsp || !mFwReady || !mTopology)
		return false;
	if (replayIdx >= t->count)
		return false;
	const SofReplayMsg *m = &t->msgs[replayIdx];
	if (m->size - 8 < SOF_CTRL_CHAN_VALUE(1) + 4 || m->size - 8 > sizeof pl) {
		SOFLOG("error: replay #%u is not a 2-channel SET_VALUE", (unsigned)replayIdx);
		return false;
	}
	memcpy(pl, m->payload, m->size - 8);
	memcpy(pl + SOF_CTRL_CHAN_VALUE(0), &value, 4);
	memcpy(pl + SOF_CTRL_CHAN_VALUE(1), &value, 4);
	bool ok = ipcTx(m->cmd, pl, m->size, NULL, 0);
	SOFDBG("%s %08x: %s", what, (unsigned)value, ok ? "ok" : "FAILED");
	if (!ok)
		SOFLOG("error: %s %08x failed", what, (unsigned)value);
	return ok;
}

/* ============================================================================ */
/* DMIC capture                                                                 */
/* ============================================================================ */

/* freeDmaMemory() equivalent that does not need the (possibly gone) VoodooHDADevice */
static void sofFreeDma(DmaMemory *d)
{
	if (!d)
		return;
	if (d->md) {
		d->md->complete();
		d->md->release();
	}
	delete d;
}

/* one-time: 64 KB buffer + BDL + page table, all below 4 GB (32-bit phy_addr, 20-bit PFNs) */
bool VoodooHDASof::dmicAlloc()
{
	SofStream *s = &mDmic;
	int iss = mDev->mInStreamsSup;

	if (s->buf)
		return true;
	s->index = iss - 1;		/* highest capture SD, never used by VoodooHDA */
	s->tag = iss;			/* tag = capture index + 1 */
	s->playback = false;
	s->sd = SOF_SD_OFFSET(s->index);
	for (int i = 0; i < mDev->mNumChannels; i++)
		if ((mDev->mChannels[i].off >> 5) == s->index) {
			SOFLOG("error: SD%d is used by VoodooHDA", s->index);
			return false;
		}

	mLow4G = true;
	bool ok = streamAlloc(s, SOF_DMIC_BUF_SIZE, "SOF DMIC");
	mPageTable = ok ? allocDma(4096, "SOF DMIC page table") : NULL;
	mLow4G = false;
	if (!ok || !mPageTable) {
		SOFLOG("error: DMIC buffer allocation failed");
		dmicFree();
		return false;
	}

	/* snd_sof_create_page_table(): 20-bit PFNs packed 2.5 bytes each */
	UInt8 *pt = (UInt8 *)mPageTable->virtAddr;
	for (UInt32 i = 0; i < SOF_DMIC_BUF_SIZE / 4096; i++) {
		UInt32 pfn = (UInt32)((s->buf->physAddr + i * 4096ULL) >> 12);
		UInt8 *e = pt + ((5 * i) >> 1);
		UInt32 w = (i & 1) ? ((e[0] & 0xF) | (pfn << 4)) : pfn;
		e[0] = (UInt8)w; e[1] = (UInt8)(w >> 8); e[2] = (UInt8)(w >> 16); e[3] = (UInt8)(w >> 24);
	}

	/* BDL: one entry per 4 KB period, IOC set (no_ipc_position=1) */
	SofBdlEntry *bdl = (SofBdlEntry *)s->bdl->virtAddr;
	s->frags = (int)(SOF_DMIC_BUF_SIZE / SOF_DMIC_PERIOD);
	for (int i = 0; i < s->frags; i++) {
		UInt64 a = s->buf->physAddr + (UInt64)i * SOF_DMIC_PERIOD;
		bdl[i].addrLo = (UInt32)a;
		bdl[i].addrHi = (UInt32)(a >> 32);
		bdl[i].size = SOF_DMIC_PERIOD;
		bdl[i].ioc = 1;
	}
	SOFDBG("DMIC buffers: SD%d tag %d buf 0x%llx pt 0x%llx", s->index, s->tag,
	       (unsigned long long)s->buf->physAddr, (unsigned long long)mPageTable->physAddr);
	return true;
}

void VoodooHDASof::dmicFree()
{
	SofStream *s = &mDmic;

	sofFreeDma(s->buf);
	s->buf = NULL;
	sofFreeDma(s->bdl);
	s->bdl = NULL;
	sofFreeDma(mPageTable);
	mPageTable = NULL;
}

/* hda_dsp_pcm_hw_params() -> hda_dsp_stream_hw_params() for the capture host stream */
bool VoodooHDASof::dmicHwParams()
{
	SofStream *s = &mDmic;
	UInt32 mask = 1U << s->index, v;

	hdaUpdate32(mPpCap + SOF_PP_PPCTL, mask, mask);
	hdaUpdate32(s->sd, SOF_SD_INT_MASK | SOF_SD_CTL_DMA_START, 0);
	pollHda(s->sd, SOF_SD_CTL_DMA_START, 0, SOF_STREAM_RUN_TIMEOUT_US, &v);
	hdaW8(s->sd + SOF_SD_STS, SOF_SD_INT_MASK);
	if (!streamReset(s))
		return false;
	hdaW32(s->sd + SOF_SD_BDLPL, 0);
	hdaW32(s->sd + SOF_SD_BDLPU, 0);
	hdaUpdate32(s->sd, SOF_SD_INT_MASK | SOF_SD_CTL_DMA_START, 0);
	pollHda(s->sd, SOF_SD_CTL_DMA_START, 0, SOF_STREAM_RUN_TIMEOUT_US, &v);
	hdaW8(s->sd + SOF_SD_STS, SOF_SD_INT_MASK);
	hdaUpdate32(s->sd, SOF_SD_CTL_TAG_MASK, (UInt32)s->tag << SOF_SD_CTL_TAG_SHIFT);
	hdaW32(s->sd + SOF_SD_CBL, SOF_DMIC_BUF_SIZE);
	hdaW16(s->sd + SOF_SD_FORMAT, SOF_DMIC_FORMAT);
	hdaW16(s->sd + SOF_SD_LVI, (UInt16)(s->frags - 1));
	hdaW32(s->sd + SOF_SD_BDLPL, (UInt32)s->bdl->physAddr);
	hdaW32(s->sd + SOF_SD_BDLPU, (UInt32)(s->bdl->physAddr >> 32));
	hdaUpdate32(s->sd, SOF_SD_INT_MASK, SOF_SD_INT_MASK);	/* INTCTL stays off: no host irq */
	if (mSpbCap) {						/* SPIB disabled (rewinds allowed) */
		hdaUpdate32(mSpbCap + SOF_SPB_SPBFCCTL, mask, 0);
		hdaW32(mSpbCap + SOF_SPB_SPIB(s->index), 0);
	}
	return true;
}

/* host DMA stop + SD back to idle and coupled; buffers are kept */
void VoodooHDASof::dmicHwStop()
{
	SofStream *s = &mDmic;
	UInt32 v;

	if (s->index < 0)
		return;
	hdaUpdate32(s->sd, SOF_SD_CTL_DMA_START | SOF_SD_INT_MASK, 0);
	pollHda(s->sd, SOF_SD_CTL_DMA_START, 0, SOF_STREAM_RUN_TIMEOUT_US, &v);
	hdaW8(s->sd + SOF_SD_STS, SOF_SD_INT_MASK);
	hdaW32(s->sd + SOF_SD_BDLPL, 0);
	hdaW32(s->sd + SOF_SD_BDLPU, 0);
	hdaW32(s->sd, 0);
	hdaUpdate32(mPpCap + SOF_PP_PPCTL, 1U << s->index, 0);
}

/* PCM_PARAMS (patched) + host DMA start + TRIG_START: the topology's pcm_params / trigger_start. Caller holds mLock. */
bool VoodooHDASof::dmicStart()
{
	SofStream *s = &mDmic;

	if (mCapturing)
		return true;
	if (mIpcBroken && (!mDsp || !recoverDsp()))
		return false;
	if (!mFwReady || !mTopology || !dmicAlloc())
		return false;
	if (!ensureD0())
		return false;
	bzero((void *)s->buf->virtAddr, SOF_DMIC_BUF_SIZE);

	struct Io {
		VoodooHDASof *s;
		bool hwParams() { return s->dmicHwParams(); }
		bool pcmParams() { return s->dmicSendPcmParams(); }
		void restoreControls() { s->dmicRestoreControls(); }
		void hostDmaStart() { s->dmicHostDmaStart(); }
		bool trigStart() { return s->replay(s->mProfile->topo->start); }
		void hwStop() { s->dmicHwStop(); }
		bool pcmFree() { return s->replay(s->mProfile->topo->pcmFree); }
	} io = { this };
	/* the order and the undo steps live in VoodooHDASofLogic.h (tested there with a mock) */
	if (!sofCaptureStart(io, &mPcmParams, &mCapturing))
		return false;
	mCaptureGen++;
	mCaptureStarts++;
	SOFLOG("DMIC capture started");
	SOFDBG("DMIC capture running: ctl %08x ldp0 %08x", (unsigned)hda32(s->sd), (unsigned)mLdp0);
	return true;
}

/* PCM_PARAMS: the topology's message with this stream's page table, size and tag patched in */
bool VoodooHDASof::dmicSendPcmParams()
{
	SofStream *s = &mDmic;
	const SofTopologyDesc *t = mProfile->topo;
	const SofReplayMsg *pm = &t->msgs[t->pcmParams.first];
	UInt8 pl[SOF_IPC_MSG_MAX_SIZE];
	if (t->pcmParams.count != 1 || pm->cmd != SOF_IPC_STREAM_PCM_PARAMS || pm->size - 8 > sizeof pl) {
		SOFLOG("error: replay #%u is not PCM_PARAMS", (unsigned)t->pcmParams.first);
		return false;
	}
	memcpy(pl, pm->payload, pm->size - 8);
	UInt32 phy = (UInt32)mPageTable->physAddr, sz = SOF_DMIC_BUF_SIZE, pages = SOF_DMIC_BUF_SIZE / 4096;
	UInt16 tag = (UInt16)s->tag;
	memcpy(pl + SOF_PCMP_PHY_ADDR, &phy, 4);
	memcpy(pl + SOF_PCMP_PAGES, &pages, 4);
	memcpy(pl + SOF_PCMP_SIZE, &sz, 4);
	memcpy(pl + SOF_PCMP_STREAM_TAG, &tag, 2);
	bool ok = ipcTx(pm->cmd, pl, pm->size, NULL, 0);
	if (mDbg || !ok)
		SOFLOG("  #%u PCM_PARAMS (pt 0x%x, %u pages, tag %u): %s", (unsigned)t->pcmParams.first, (unsigned)phy,
		       (unsigned)pages, (unsigned)tag, ok ? "ok" : "FAILED");
	return ok;
}

/* keep the user's gain across stream setups (the topology default is what init's switch/volume set) */
void VoodooHDASof::dmicRestoreControls()
{
	if (mVolLevel != SOF_VOL_DEFAULT)
		sendCtrl(mProfile->topo->ctrlVolume, kSofVolGain[mVolLevel], "capture volume");
	if (mMuted)
		sendCtrl(mProfile->topo->ctrlSwitch, 0, "capture switch");
}

/* trigger START: host DMA first, then IPC (sof_pcm_trigger, ipc_first=false) */
void VoodooHDASof::dmicHostDmaStart()
{
	SofStream *s = &mDmic;
	mLdp0 = hda32(mPpCap + 0x10 + 0x10 * (UInt32)s->index + 0x8);
	hdaUpdate32(s->sd, SOF_SD_CTL_DMA_START | SOF_SD_INT_MASK, SOF_SD_CTL_DMA_START | SOF_SD_INT_MASK);
}

/* trigger STOP: IPC first, then host DMA; then PCM_FREE. Buffers are kept. Caller holds mLock. */
void VoodooHDASof::dmicStop()
{
	struct Io {
		VoodooHDASof *s;
		void trigStop() { s->replay(s->mProfile->topo->stop); SOFLOG("DMIC capture stopped"); }
		void hwStop() { s->dmicHwStop(); }
		void pcmFree() { s->replay(s->mProfile->topo->pcmFree); }
	} io = { this };
	sofCaptureStop(io, mDmic.buf != NULL, &mPcmParams, &mCapturing);
}

/* ============================================================================ */
/* M5: idle power — D0i3 while no engine captures (hda_dsp_set_D0_state, IPC3)  */
/* ============================================================================ */

/* hda_dsp_wait_d0i3c_done(): D0I3C.CIP clear (Linux: 50 tries x 10-15 us) */
bool VoodooHDASof::waitD0i3cIdle()
{
	for (int i = 0; i < 100; i++) {
		if (!(hda8(SOF_VS_D0I3C) & SOF_VS_D0I3C_CIP))
			return true;
		IODelay(10);
	}
	return false;
}

/* compact PM_GATE IPC (cnl_ipc_send_msg + cnl_compact_ipc_compress): flags in HIPCIDD, no mailbox */
bool VoodooHDASof::pmGate(UInt32 flags)
{
	UInt32 v, waited = 0;

	if (dsp32(SOF_CNL_HIPCIDR) & SOF_IPC_BUSY)
		SOFLOG("warning: PM_GATE: HIPCIDR still busy (%08x)", (unsigned)dsp32(SOF_CNL_HIPCIDR));
	dspW32(SOF_CNL_HIPCIDD, flags);
	dspW32(SOF_CNL_HIPCIDR, SOF_IPC_BUSY | SOF_IPC_MSG_COMPACT | SOF_IPC_PM_GATE_COMPACT);
	for (;;) {
		v = dsp32(SOF_CNL_HIPCIDA);
		if (v & SOF_IPC_DONE)
			break;
		serviceNotification();
		if (waited >= SOF_IPC_TIMEOUT_US) {
			SOFLOG("error: PM_GATE %02x timeout (IDR %08x IDA %08x)", (unsigned)flags,
			       (unsigned)dsp32(SOF_CNL_HIPCIDR), (unsigned)v);
			mIpcTimeouts++;
			markIpcBroken("PM_GATE timeout");
			return false;
		}
		if (waited < 2000) { IODelay(20); waited += 20; } else { IOSleep(1); waited += 1000; }
	}
	dspUpdate32(SOF_CNL_HIPCIDA, SOF_IPC_DONE, SOF_IPC_DONE);	/* cnl_ipc_dsp_done */
	SOFDBG("PM_GATE %02x done (IDA %08x, %u us)", (unsigned)flags, (unsigned)v, (unsigned)waited);
	return true;
}

/*
 * hda_dsp_set_D0_state(): D0I3C.I3 first, then PM_GATE (D0i3: power gating allowed, no DMA
 * trace; D0i0: PPG). If the IPC fails the register goes back. Caller holds mLock.
 */
bool VoodooHDASof::setD0i3(bool enter)
{
	UInt8 want = enter ? SOF_VS_D0I3C_I3 : 0;

	if (!mDsp || !mFwReady)
		return false;
	if (!waitD0i3cIdle()) {
		SOFLOG("error: D0I3C CIP timeout before update (%02x)", (unsigned)hda8(SOF_VS_D0I3C));
		return false;
	}
	hdaW8(SOF_VS_D0I3C, (UInt8)((hda8(SOF_VS_D0I3C) & ~SOF_VS_D0I3C_I3) | want));
	IODelay(40);
	if (!waitD0i3cIdle() || ((hda8(SOF_VS_D0I3C) ^ want) & SOF_VS_D0I3C_I3)) {
		SOFLOG("error: D0I3C update to %02x failed (%02x)", (unsigned)want, (unsigned)hda8(SOF_VS_D0I3C));
		return false;
	}
	if (!pmGate(enter ? SOF_PM_NO_DMA_TRACE : SOF_PM_PPG)) {
		hdaW8(SOF_VS_D0I3C, (UInt8)((hda8(SOF_VS_D0I3C) & ~SOF_VS_D0I3C_I3) | (enter ? 0 : SOF_VS_D0I3C_I3)));
		IODelay(40);
		waitD0i3cIdle();
		return false;
	}
	mD0i3 = enter;
	if (enter)
		mD0i3Entries++;
	else
		mD0i3Exits++;
	SOFLOG("DSP %s (D0I3C %02x)", enter ? "idle: D0i3" : "awake: D0i0", (unsigned)hda8(SOF_VS_D0I3C));
	publishHealth();
	return true;
}

/* D0i0 before an IPC; a DSP that does not wake marks IPC broken. Caller holds mLock. */
bool VoodooHDASof::ensureD0()
{
	if (mIpcBroken)
		return false;
	if (!mD0i3 || setD0i3(false))
		return true;
	markIpcBroken("DSP does not leave D0i3");
	return false;
}

/* register-level D0i3 exit for paths that cannot talk to the DSP (shutdown, broken IPC) */
void VoodooHDASof::leaveD0i3Hw()
{
	UInt8 d0i3c = hda8(SOF_VS_D0I3C);

	if (d0i3c & SOF_VS_D0I3C_I3) {
		hdaW8(SOF_VS_D0I3C, (UInt8)(d0i3c & ~SOF_VS_D0I3C_I3));
		waitD0i3cIdle();
	}
	mD0i3 = false;
}

/* Caller holds mLock. */
void VoodooHDASof::markIpcBroken(const char *why)
{
	if (mIpcBroken)
		return;
	mIpcBroken = true;
	SOFLOG("error: %s, no more IPC until the DSP is rebooted", why);
	setLastError("%s", why);
	if (mCaptureUsers)		/* someone is recording right now: do not wait for the next start */
		scheduleWatch(why);
	publishHealth();
}

/*
 * The DSP stopped answering: power it down and boot it again, then load the topology. Only
 * from dmicStart (no capture running). The user's volume/mute are put back by dmicStart.
 * At most SOF_MAX_RECOVERIES per boot, so a dead DSP does not cost a full boot on every start.
 * Caller holds mLock.
 */
bool VoodooHDASof::recoverDsp()
{
	if (mStopping || mRecoveries >= SOF_MAX_RECOVERIES)	/* never reboot the DSP during stop/shutdown */
		return false;
	/*
	 * The boot borrows VoodooHDA's SD0 and SD(ISS). Hold VoodooHDA's lock meanwhile so it cannot
	 * start (and reprogram) them halfway through, and our cleanup cannot stop a stream it just
	 * started. Try-lock only: we hold the audio workloop gate, and a VoodooHDA thread holding its
	 * lock may be waiting for that gate.
	 */
	bool locked = false;
	for (int i = 0; i < 50 && !(locked = mDev->trylock(__FUNCTION__)); i++)
		IOSleep(1);
	if (!locked) {
		SOFLOG("DSP recovery postponed: VoodooHDA busy");
		return false;
	}
	if ((hda32(SOF_SD_OFFSET(0)) | hda32(SOF_SD_OFFSET(mDev->mInStreamsSup))) & SOF_SD_CTL_DMA_START) {
		mDev->unlock(__FUNCTION__);
		SOFLOG("DSP recovery postponed: VoodooHDA is playing or recording on SD0/SD%d",
		       mDev->mInStreamsSup);
		return false;
	}
	mRecoveries++;
	SOFLOG("DSP recovery %u of %u: rebooting the DSP", (unsigned)mRecoveries, (unsigned)SOF_MAX_RECOVERIES);
	dmicHwStop();
	mCapturing = mPcmParams = mTopology = false;
	leaveD0i3Hw();
	coreResetPowerDown(SOF_CORE0);
	mFwReady = false;
	mIpcBroken = false;
	bool ok = bootFirmware();
	mDev->unlock(__FUNCTION__);
	if (!ok) {
		mIpcBroken = true;
		mRecoveriesFailed++;
		setLastError("DSP recovery failed: firmware boot");
		SOFLOG("DSP recovery failed: firmware boot");
		return false;
	}
	mTopology = true;
	if (!replayInit()) {
		mTopology = false;		/* partial pipeline dies with the next power-down */
		mIpcBroken = true;
		mRecoveriesFailed++;
		setLastError("DSP recovery failed: topology");
		SOFLOG("DSP recovery failed: topology");
		return false;
	}
	mRecoveriesOk++;
	SOFLOG("DSP recovery done");
	armIdle();
	return true;
}

/* (re)start the idle countdown; idleFired checks again that nobody captures. Caller holds mLock. */
void VoodooHDASof::armIdle()
{
	if (!mPmEnabled || !mIdleTimer || mStopping || mD0i3 || mCaptureUsers || mIpcBroken)
		return;
	mIdleTimer->setTimeoutMS(SOF_IDLE_D0I3_MS);	/* replaces a pending timeout */
}

void VoodooHDASof::idleFired(OSObject *owner, IOTimerEventSource *)
{
	VoodooHDASof *self = OSDynamicCast(VoodooHDASof, owner);

	if (!self)
		return;
	IOLockLock(self->mLock);
	if (!self->mStopping && !self->mD0i3 && !self->mCaptureUsers && !self->mCapturing &&
	    !self->mIpcBroken && self->mFwReady && self->mTopology && self->mDsp)
		self->setD0i3(true);
	IOLockUnlock(self->mLock);
}

/* ---- watchdog: restart a stalled or broken capture ---- */

/* Caller holds mLock or is the engine's poll timer; never blocks, never takes mLock. */
void VoodooHDASof::scheduleWatch(const char *why)
{
	if (!mWatchTimer || mStopping || mWatchActive || !mWatchTimer->getWorkLoop())
		return;
	if (OSCompareAndSwap(0, 1, &mWatchPending)) {
		SOFLOG("watchdog: %s while capturing, restart scheduled", why);
		mWatchTimer->setTimeoutMS(1);
	}
}

void VoodooHDASof::captureStalled()
{
	mStalls++;
	scheduleWatch("capture position frozen");
}

/*
 * On mIdleLoop (not the audio workloop): with mLock held, restart the DMIC stream for the engines
 * that are still running. First the light way (TRIG_STOP/PCM_FREE + PCM_PARAMS/TRIG_START), then,
 * if IPC is broken or that fails, a full DSP reboot through dmicStart -> recoverDsp. Rate limited:
 * one run per SOF_WATCH_MIN_GAP_MS, SOF_MAX_WATCHDOG runs per boot. The engines notice the new
 * capture generation and re-anchor their time stamps.
 */
void VoodooHDASof::watchFired(OSObject *owner, IOTimerEventSource *)
{
	VoodooHDASof *self = OSDynamicCast(VoodooHDASof, owner);
	uint64_t now, ns;

	if (!self)
		return;
	IOLockLock(self->mLock);
	self->mWatchPending = 0;
	if (self->mStopping || !self->mDsp || !self->mCaptureUsers) {
		IOLockUnlock(self->mLock);
		return;
	}
	clock_get_uptime(&now);
	absolutetime_to_nanoseconds(now, &ns);
	UInt32 wait = 0;
	switch (sofWatchDecide(ns, self->mLastWatchNs, self->mWatchRuns, SOF_MAX_WATCHDOG, SOF_WATCH_MIN_GAP_MS, &wait)) {
	case kSofWatchLimit:
		self->setLastError("watchdog limit reached (%u restarts)", (unsigned)self->mWatchRuns);
		self->publishHealth();
		IOLockUnlock(self->mLock);
		return;
	case kSofWatchPostpone:
		/*
		 * Cooldown: the request is postponed, not dropped. The engine reports a frozen position
		 * only once per capture generation, so a dropped request would leave the mic silent.
		 * Still bounded by the run count.
		 */
		self->mWatchPending = 1;
		SOFLOG("watchdog: in cooldown, restart postponed by %u ms", (unsigned)wait);
		self->mWatchTimer->setTimeoutMS(wait);
		IOLockUnlock(self->mLock);
		return;
	case kSofWatchRun:
		break;
	}
	self->mLastWatchNs = ns;
	self->mWatchRuns++;
	self->mWatchActive = true;
	SOFLOG("watchdog: restarting the DMIC stream (%u of %u)", (unsigned)self->mWatchRuns, (unsigned)SOF_MAX_WATCHDOG);
	bool ok = false;
	if (!self->mIpcBroken && self->mFwReady && self->mTopology) {
		self->dmicStop();
		ok = self->dmicStart();
	}
	if (!ok) {
		if (self->mCapturing) {
			self->dmicHwStop();
			self->mCapturing = false;
		}
		self->mPcmParams = false;
		if (!self->mIpcBroken) {
			self->mIpcBroken = true;	/* dmicStart reboots the DSP when IPC is broken */
			self->setLastError("watchdog: light restart failed");
		}
		ok = self->dmicStart();
	}
	SOFLOG("watchdog: %s", ok ? "capture running again" : "restart failed, the microphone stays silent");
	if (!ok)
		self->setLastError("watchdog: restart failed");
	self->mWatchActive = false;
	self->publishHealth();
	IOLockUnlock(self->mLock);
}

bool VoodooHDASof::testFault(const char *what)
{
	if (!mDbg || !what)
		return false;
	bool ok = false;
	IOLockLock(mLock);
	if (!strcmp(what, "stall") && mCapturing && mDmic.index >= 0) {
		hdaUpdate32(mDmic.sd, SOF_SD_CTL_DMA_START, 0);	/* the position freezes; state says capturing */
		SOFLOG("test: DMIC host DMA stopped behind the driver's back");
		ok = true;
	} else if (!strcmp(what, "ipc") && mFwReady) {
		markIpcBroken("test: IPC marked broken");
		ok = true;
	}
	IOLockUnlock(mLock);
	return ok;
}

/* ---- health ---- */

void VoodooHDASof::setLastError(const char *fmt, ...)
{
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(mLastError, sizeof mLastError, fmt, ap);
	va_end(ap);
}

/* "SofHealth" on the VoodooHDA device: ioreg -l -w0 | grep SofHealth, or sofctl status. Caller holds mLock. */
void VoodooHDASof::publishHealth()
{
	OSDictionary *d = OSDictionary::withCapacity(24);
	if (!d || !mDev) {
		if (d)
			d->release();
		return;
	}
	const char *state = !mFwReady ? (mIpcBroken ? "dsp-down" : "no-firmware") : mIpcBroken ? "ipc-broken" :
			    mCapturing ? "capturing" : mD0i3 ? "idle-d0i3" : "idle";
	char abi[16], fmt[64];
	snprintf(abi, sizeof abi, "%u:%u:%u", (unsigned)((mProfile->fw->abi >> 24) & 0xFF),
		 (unsigned)((mProfile->fw->abi >> 12) & 0xFFF), (unsigned)(mProfile->fw->abi & 0xFFF));
	snprintf(fmt, sizeof fmt, "%u Hz %u ch %u bit, ring %u, period %u", (unsigned)mProfile->capture.rateHz,
		 (unsigned)mProfile->capture.channels, (unsigned)mProfile->capture.bits,
		 (unsigned)mProfile->capture.ringBytes, (unsigned)mProfile->capture.periodBytes);
	struct { const char *k; UInt32 v; } n[] = {
		{ "BootMs", mBootMs }, { "CaptureStarts", mCaptureStarts }, { "CaptureUsers", mCaptureUsers },
		{ "D0i3Entries", mD0i3Entries }, { "D0i3Exits", mD0i3Exits }, { "IpcTimeouts", mIpcTimeouts },
		{ "IpcErrors", mIpcErrors }, { "Recoveries", mRecoveriesOk }, { "RecoveriesFailed", mRecoveriesFailed },
		{ "Stalls", mStalls }, { "WatchdogRestarts", mWatchRuns }, { "Notifications", mNotifyCount },
		{ "RecoveryAttempts", mRecoveriesOk + mRecoveriesFailed }, { "SchemaVersion", gSofCatalogSchema },
	};
	for (size_t i = 0; i < sizeof n / sizeof n[0]; i++) {
		OSNumber *num = OSNumber::withNumber((unsigned long long)n[i].v, 32);
		if (num) {
			d->setObject(n[i].k, num);
			num->release();
		}
	}
	struct { const char *k; const char *v; } str[] = {
		{ "State", state }, { "LastError", mLastError[0] ? mLastError : "none" },
		{ "Profile", mProfile->id }, { "ProfileStatus", mProfile->status }, { "Platform", mProfile->platform->id },
		{ "Backend", mProfile->platform->backend }, { "Firmware", mProfile->fw->id },
		{ "FirmwareABI", abi }, { "Topology", mProfile->topo->id }, { "CaptureFormat", fmt },
		{ "MatchState", "matched" },
	};
	for (size_t i = 0; i < sizeof str / sizeof str[0]; i++) {
		OSString *o = OSString::withCString(str[i].v);
		if (o) {
			d->setObject(str[i].k, o);
			o->release();
		}
	}
	mDev->setProperty("SofHealth", d);
	d->release();
}

/* ---- public capture API (VoodooHDASofEngine) ---- */

bool VoodooHDASof::captureReady()
{
	return mFwReady && mTopology && mDmic.buf;
}

/* both engines (raw and noise-reduced) share the one DMIC stream */
bool VoodooHDASof::captureStart()
{
	IOLockLock(mLock);
	bool ok = mDsp && (mCaptureUsers > 0 || dmicStart());
	if (ok)
		mCaptureUsers++;
	if (mCaptureUsers == 1 || !ok)
		publishHealth();
	IOLockUnlock(mLock);
	return ok;
}

void VoodooHDASof::captureStop()
{
	IOLockLock(mLock);
	if (mCaptureUsers > 0 && --mCaptureUsers == 0 && mDsp && mFwReady) {
		dmicStop();
		armIdle();
		publishHealth();
	}
	IOLockUnlock(mLock);
}

/* current write position in the ring, in frames (host DMA linear position since start) */
UInt32 VoodooHDASof::captureFrame()
{
	if (!mDsp || !mCapturing || mDmic.index < 0)
		return 0;
	UInt32 ldp = hda32(mPpCap + 0x10 + 0x10 * (UInt32)mDmic.index + 0x8);
	return ((ldp - mLdp0) % SOF_DMIC_BUF_SIZE) / SOF_DMIC_FRAME_BYTES;
}

UInt32 VoodooHDASof::captureBytes()
{
	if (!mDsp || !mCapturing || mDmic.index < 0)
		return 0;
	return hda32(mPpCap + 0x10 + 0x10 * (UInt32)mDmic.index + 0x8) - mLdp0;
}

void *VoodooHDASof::captureBuffer()
{
	return mDmic.buf ? (void *)mDmic.buf->virtAddr : NULL;
}

bool VoodooHDASof::setCaptureVolume(UInt32 level)
{
	if (level > SOF_VOL_STEPS)
		level = SOF_VOL_STEPS;
	IOLockLock(mLock);
	bool ok = sendCtrl(mProfile->topo->ctrlVolume, kSofVolGain[level], "capture volume");
	bool keep = ok || (mIpcBroken && mFwReady);	/* broken: dmicStart applies it after recovery */
	if (keep)
		mVolLevel = level;
	armIdle();
	IOLockUnlock(mLock);
	return keep;
}

bool VoodooHDASof::setCaptureMute(bool mute)
{
	IOLockLock(mLock);
	bool ok = sendCtrl(mProfile->topo->ctrlSwitch, mute ? 0 : 1, "capture switch");
	bool keep = ok || (mIpcBroken && mFwReady);
	if (keep)
		mMuted = mute;
	armIdle();
	IOLockUnlock(mLock);
	return keep;
}

/* ============================================================================ */
/* lifecycle                                                                    */
/* ============================================================================ */

bool VoodooHDASof::start()
{
	SOFLOG("enabled (step %u/%u%s), device %08x subsys %08x", (unsigned)mStep, (unsigned)kSofStepMax,
	       mDbg ? ", debug" : "", (unsigned)mDev->mDeviceId, (unsigned)mDev->mSubDeviceId);
	SOFLOG("profile %s (%s, %s): platform %s, firmware %s, topology %s, %u Hz %u ch %u bit",
	       mProfile->id, mProfile->label, mProfile->status, mProfile->platform->id, mProfile->fw->id,
	       mProfile->topo->id, (unsigned)mProfile->capture.rateHz, (unsigned)mProfile->capture.channels,
	       (unsigned)mProfile->capture.bits);

	findCaps();
	if (!mPpCap)
		SOFLOG("warning: no PP capability — DSP not exposed by this controller");
	if (!mapDsp())
		return false;
	if (mDbg || mStep <= kSofStepProbe) {
		dumpStreams();
		dumpConfig();
		dumpState("probe");
	}

	if (mStep <= kSofStepProbe) {
		SOFLOG("step %u reached, stopping here", (unsigned)mStep);
		return true;
	}

	uint64_t t0, t1, ns;
	clock_get_uptime(&t0);
	bool ok = bootFirmware();
	clock_get_uptime(&t1);
	absolutetime_to_nanoseconds(t1 - t0, &ns);
	SOFLOG("boot sequence %s after %llu ms", ok ? "finished" : "FAILED", (unsigned long long)(ns / 1000000));
	mBootMs = (UInt32)(ns / 1000000);
	if (!ok)
		setLastError("firmware boot failed");
	if (!ok || mStep < kSofStepIpc || !mFwReady)
		return ok;

	/* mailbox (parsed at FW_READY) + topology */
	if (!mHostBoxSize || !mDspBoxSize) {
		SOFLOG("no mailbox windows, IPC not possible");
		return true;		/* DSP stays booted; no IPC */
	}
	SOFDBG("replaying topology %s (#%u-%u)", mProfile->topo->id, (unsigned)mProfile->topo->init.first,
	       (unsigned)(mProfile->topo->init.first + mProfile->topo->init.count - 1));
	if (!replayInit()) {		/* a partial topology is freed as far as it was created */
		teardownTopology();
		return true;
	}
	if (mStep < kSofStepEngine) {
		SOFLOG("step %u reached (IPC OK)", (unsigned)mStep);
		teardownTopology();
		return true;
	}

	if (!dmicAlloc()) {
		teardownTopology();
		return true;
	}
	SOFLOG("ready: firmware booted, topology loaded, DMIC buffers allocated%s",
	       mPmEnabled ? "" : " (idle D0i3 off: voodoosofpm=0)");
	mIdleLoop = IOWorkLoop::workLoop();		/* idle timer and watchdog: never the audio workloop */
	if (mPmEnabled) {
		mIdleTimer = mIdleLoop ? IOTimerEventSource::timerEventSource(this, &VoodooHDASof::idleFired) : NULL;
		if (!mIdleTimer || mIdleLoop->addEventSource(mIdleTimer) != kIOReturnSuccess) {
			SOFLOG("warning: no idle timer, DSP stays in D0i0");
			if (mIdleTimer) {
				mIdleTimer->release();
				mIdleTimer = NULL;
			}
		}
	}
	mWatchTimer = mIdleLoop ? IOTimerEventSource::timerEventSource(this, &VoodooHDASof::watchFired) : NULL;
	if (!mWatchTimer || mIdleLoop->addEventSource(mWatchTimer) != kIOReturnSuccess) {
		SOFLOG("warning: no watchdog timer, a stalled capture is not restarted automatically");
		if (mWatchTimer) {
			mWatchTimer->release();
			mWatchTimer = NULL;
		}
	}
	IOLockLock(mLock);
	armIdle();
	publishHealth();
	IOLockUnlock(mLock);
	return true;
}

/*
 * Restart/shutdown. d17 called stop() here, which wakes the DSP and tears the topology down
 * over IPC; restarts took ~50 s longer. This only touches registers with short polls: stop the
 * DMIC DMA, leave D0i3, reset and power down core 0. The DSP is booted from scratch next time
 * anyway. If mLock is busy, the DSP is left as it is rather than risking a hang.
 */
void VoodooHDASof::shutdownQuick()
{
	if (!mDsp)
		return;
	if (mLock && !IOLockTryLock(mLock)) {
		SOFLOG("shutdown: busy, DSP left as it is");
		return;
	}
	mStopping = true;
	if (mIdleTimer)
		mIdleTimer->cancelTimeout();
	if (mWatchTimer)
		mWatchTimer->cancelTimeout();
	if (mCapturing) {
		dmicHwStop();
		mCapturing = false;
	}
	leaveD0i3Hw();
	if (mDspPowered || mFwReady) {
		coreResetPowerDown(SOF_CORE0);
		mFwReady = false;
	}
	SOFLOG("shutdown: DSP powered down (D0I3C %02x)", (unsigned)hda8(SOF_VS_D0I3C));
	if (mLock)
		IOLockUnlock(mLock);
}

void VoodooHDASof::stop()
{
	SOFDBG("stop");
	if (mLock) {
		IOLockLock(mLock);
		mStopping = true;
		IOLockUnlock(mLock);
	}
	if (mIdleTimer) {				/* idleFired takes mLock: not held here */
		mIdleTimer->cancelTimeout();
		if (mIdleLoop)
			mIdleLoop->removeEventSource(mIdleTimer);	/* waits for a running action */
		mIdleTimer->release();
		mIdleTimer = NULL;
	}
	if (mWatchTimer) {				/* watchFired takes mLock as well */
		mWatchTimer->cancelTimeout();
		if (mIdleLoop)
			mIdleLoop->removeEventSource(mWatchTimer);
		/*
		 * Not released here: an engine's poll timer can still call captureStalled() without mLock
		 * until the engines are gone. They hold a reference to us, so free() releases it.
		 */
	}
	if (mIdleLoop) {
		mIdleLoop->release();
		mIdleLoop = NULL;
	}
	if (mLock)
		IOLockLock(mLock);
	powerDownDsp();
	if (mLock)
		IOLockUnlock(mLock);
	if (mDspMap) {
		mDspMap->release();
		mDspMap = NULL;
		mDsp = NULL;
	}
}

void VoodooHDASof::free()
{
	stop();
	if (mWatchTimer) {
		mWatchTimer->release();
		mWatchTimer = NULL;
	}
	dmicFree();		/* only now: the capture engine may have used the buffer until here */
	if (mLock) {
		IOLockFree(mLock);
		mLock = NULL;
	}
	OSObject::free();
}
