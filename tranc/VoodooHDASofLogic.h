// SPDX-License-Identifier: BSD-3-Clause
/*
 * VoodooHDASofLogic.h — the decisions of the SOF lifecycle, without IOKit: what to send, in which
 * order, and what to undo when a step fails. VoodooHDASof calls these with small adapters around
 * its real IPC and register code; tests/test-sof-logic.sh runs the very same code against a mock
 * that can fail at any step (plan v2, 20.2: L01-L04, L07, L08).
 *
 * Needs UInt8/UInt16/UInt32 and uint64_t to be defined before it is included.
 */
#ifndef _VOODOO_HDA_SOF_LOGIC_H
#define _VOODOO_HDA_SOF_LOGIC_H

#define SOF_LOGIC_NO_CREATOR	0xFFFFU

/*
 * Topology init: the messages [first, first + count) in order, stopping at the first failure.
 * *done counts the acknowledged ones; teardown uses it to free only what was really created.
 * T: bool send(UInt32 index).
 */
template <class T>
static inline bool sofTopologyInit(T &io, UInt32 first, UInt32 count, UInt32 *done)
{
	*done = 0;
	for (UInt32 i = 0; i < count; i++) {
		if (!io.send(first + i))
			return false;
		*done = i + 1;
	}
	return true;
}

/* a teardown message frees something init created: owned only if that init message was acknowledged */
static inline bool sofOwns(const UInt16 *creator, UInt32 initFirst, UInt32 initDone, UInt32 idx)
{
	UInt32 c = creator[idx];
	return c != SOF_LOGIC_NO_CREATOR && c >= initFirst && c < initFirst + initDone;
}

/* Teardown: every free whose resource exists, in the recorded order. Returns how many were skipped. */
template <class T>
static inline UInt32 sofTopologyTeardown(T &io, const UInt16 *creator, UInt32 initFirst, UInt32 initDone,
					 UInt32 first, UInt32 count)
{
	UInt32 skipped = 0;
	for (UInt32 i = 0; i < count; i++) {
		if (!sofOwns(creator, initFirst, initDone, first + i)) {
			skipped++;
			continue;
		}
		io.send(first + i);		/* a failed free is logged by the sender; the rest still go out */
	}
	return skipped;
}

/*
 * Capture start, after the buffers exist and the DSP is in D0 (sof_pcm_hw_params + trigger):
 *   host DMA params -> PCM_PARAMS -> restore the user's gain/mute -> host DMA run -> TRIG_START.
 * A failure undoes exactly what was done: hwStop for the host side, PCM_FREE once PCM_PARAMS went
 * through. *pcmParams / *capturing follow the DSP state.
 * T: bool hwParams(); bool pcmParams(); void restoreControls(); void hostDmaStart();
 *    bool trigStart(); void hwStop(); bool pcmFree();
 */
template <class T>
static inline bool sofCaptureStart(T &io, bool *pcmParams, bool *capturing)
{
	if (*capturing)
		return true;
	if (!io.hwParams()) {
		io.hwStop();
		return false;
	}
	if (!io.pcmParams()) {
		io.hwStop();
		return false;
	}
	*pcmParams = true;
	io.restoreControls();
	io.hostDmaStart();
	if (!io.trigStart()) {
		io.hwStop();
		io.pcmFree();
		*pcmParams = false;
		return false;
	}
	*capturing = true;
	return true;
}

/* Capture stop: TRIG_STOP (IPC first), host DMA stop, then PCM_FREE. Safe to call in any state. */
template <class T>
static inline void sofCaptureStop(T &io, bool haveBuffers, bool *pcmParams, bool *capturing)
{
	if (*capturing) {
		io.trigStop();
		*capturing = false;
	}
	if (haveBuffers)
		io.hwStop();
	if (*pcmParams) {
		io.pcmFree();
		*pcmParams = false;
	}
}

/*
 * Profile matching (plan 16.2) over rules with vendor/device/subVendor/subDevice/revision/flags/
 * profile fields: bit 0 of flags = the rule checks the subsystem, bit 1 = the revision. The most
 * specific matching rule wins; two equally specific rules that name different profiles are
 * ambiguous. Returns 0 = no rule matches, 1 = *profile is the match, 2 = ambiguous.
 */
template <class R>
static inline int sofBestMatch(const R *rules, UInt32 n, UInt32 profiles, UInt16 ven, UInt16 dev, UInt16 subVen,
			       UInt16 subDev, UInt8 rev, UInt32 *profile)
{
	int best = -1, state = 0;
	for (UInt32 i = 0; i < n; i++) {
		const R &m = rules[i];
		if (m.vendor != ven || m.device != dev || m.profile >= profiles)
			continue;
		if ((m.flags & 1U) && (m.subVendor != subVen || m.subDevice != subDev))
			continue;
		if ((m.flags & 2U) && m.revision != rev)
			continue;
		int spec = ((m.flags & 1U) ? 2 : 0) + ((m.flags & 2U) ? 1 : 0);
		if (spec > best) {
			best = spec;
			*profile = m.profile;
			state = 1;
		} else if (spec == best && *profile != m.profile) {
			state = 2;
		}
	}
	return state;
}

/*
 * Watchdog: run now, postpone to the end of the cooldown, or stop because the budget is used up.
 * Never drops a request while there is budget left (the engines report a freeze only once per
 * capture generation).
 */
enum SofWatchAction { kSofWatchRun, kSofWatchPostpone, kSofWatchLimit };

static inline SofWatchAction sofWatchDecide(uint64_t nowNs, uint64_t lastNs, UInt32 runs, UInt32 maxRuns,
					    UInt32 gapMs, UInt32 *waitMs)
{
	*waitMs = 0;
	if (runs >= maxRuns)
		return kSofWatchLimit;
	uint64_t gap = (uint64_t)gapMs * 1000000ULL;
	if (lastNs && nowNs >= lastNs && nowNs - lastNs < gap) {
		*waitMs = (UInt32)((gap - (nowNs - lastNs)) / 1000000ULL) + 1;
		return kSofWatchPostpone;
	}
	return kSofWatchRun;
}

#endif /* _VOODOO_HDA_SOF_LOGIC_H */
