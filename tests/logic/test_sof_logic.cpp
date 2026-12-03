// Mock tests for tranc/VoodooHDASofLogic.h (plan v2, 20.2): the driver's real lifecycle code, run
// against an IPC/hardware mock that can fail at any step. Built and run by tests/test-sof-logic.sh,
// which passes the reference topology's ownership table (from sof/profile_tool.py) as REF_CREATOR.
#include <cstdint>
#include <cstdio>
#include <string>
#include <vector>
typedef uint8_t UInt8;
typedef uint16_t UInt16;
typedef uint32_t UInt32;
#include "../../tranc/VoodooHDASofLogic.h"

static int pass, failed;
#define CHECK(name, cond) do { if (cond) { pass++; std::printf("ok    %s\n", name); } \
	else { failed++; std::printf("FAIL  %s (%s:%d)\n", name, __FILE__, __LINE__); } } while (0)

/* reference topology: init #INIT_FIRST..+INIT_COUNT, teardown #TD_FIRST..+TD_COUNT */
static const UInt16 kCreator[] = { REF_CREATOR };
static const UInt32 N = sizeof kCreator / sizeof kCreator[0];

struct Ipc {
	int failAt = -1;			/* index that fails, -1 = none */
	std::vector<UInt32> sent;
	bool send(UInt32 i) { sent.push_back(i); return (int)i != failAt; }
};

static UInt32 newsBefore(UInt32 done)		/* resources created by the first `done` init messages */
{
	UInt32 n = 0;
	for (UInt32 i = TD_FIRST; i < TD_FIRST + TD_COUNT; i++)
		if (kCreator[i] >= INIT_FIRST && kCreator[i] < INIT_FIRST + done)
			n++;
	return n;
}

static void topology()
{
	CHECK("reference table: teardown is the last operation", TD_FIRST + TD_COUNT == N);
	/* full init: everything sent, every free sent, in the recorded order */
	Ipc io; UInt32 done = 99;
	bool ok = sofTopologyInit(io, INIT_FIRST, INIT_COUNT, &done);
	CHECK("init: all messages acknowledged", ok && done == INIT_COUNT && io.sent.size() == INIT_COUNT);
	io.sent.clear();
	UInt32 skipped = sofTopologyTeardown(io, kCreator, INIT_FIRST, done, TD_FIRST, TD_COUNT);
	bool order = io.sent.size() == TD_COUNT;
	for (UInt32 i = 0; order && i < TD_COUNT; i++)
		order = io.sent[i] == TD_FIRST + i;
	CHECK("teardown after a full init frees everything, in order", skipped == 0 && order);

	/* L01: the first init message fails -> nothing else is sent, nothing to free */
	Ipc f; f.failAt = INIT_FIRST;
	ok = sofTopologyInit(f, INIT_FIRST, INIT_COUNT, &done);
	CHECK("L01 first init message fails: stops there", !ok && done == 0 && f.sent.size() == 1);
	f.sent.clear();
	skipped = sofTopologyTeardown(f, kCreator, INIT_FIRST, done, TD_FIRST, TD_COUNT);
	CHECK("L01 ... and teardown sends no free", f.sent.empty() && skipped == TD_COUNT);

	/* L02: init stops at every possible message -> teardown frees exactly what was created */
	bool all = true;
	for (UInt32 k = 0; k < INIT_COUNT; k++) {
		Ipc p; p.failAt = INIT_FIRST + k;
		sofTopologyInit(p, INIT_FIRST, INIT_COUNT, &done);
		if (done != k || p.sent.size() != k + 1) { all = false; break; }
		p.sent.clear();
		sofTopologyTeardown(p, kCreator, INIT_FIRST, done, TD_FIRST, TD_COUNT);
		if (p.sent.size() != newsBefore(k)) { all = false; break; }
		for (UInt32 s : p.sent)
			if (kCreator[s] >= INIT_FIRST + k) all = false;
	}
	CHECK("L02 partial init (each of the init messages failing): only owned resources are freed", all);
}

struct Stream {
	std::vector<std::string> calls;
	std::string fail;			/* the call that fails */
	bool step(const char *c) { calls.push_back(c); return fail != c; }
	bool hwParams() { return step("hwParams"); }
	bool pcmParams() { return step("pcmParams"); }
	void restoreControls() { step("restoreControls"); }
	void hostDmaStart() { step("hostDmaStart"); }
	bool trigStart() { return step("trigStart"); }
	void hwStop() { step("hwStop"); }
	bool pcmFree() { return step("pcmFree"); }
	void trigStop() { step("trigStop"); }
	std::string str() const { std::string s; for (auto &c : calls) s += (s.empty() ? "" : ",") + c; return s; }
};

static void capture()
{
	struct { const char *fail, *expect; } cases[] = {
		{ "hwParams", "hwParams,hwStop" },
		{ "pcmParams", "hwParams,pcmParams,hwStop" },
		{ "trigStart", "hwParams,pcmParams,restoreControls,hostDmaStart,trigStart,hwStop,pcmFree" },
	};
	for (auto &c : cases) {
		Stream s; s.fail = c.fail;
		bool pcm = false, cap = false;
		bool ok = sofCaptureStart(s, &pcm, &cap);
		std::string name = std::string("L03 ") + c.fail + " fails: undoes exactly what was done";
		CHECK(name.c_str(), !ok && !pcm && !cap && s.str() == c.expect);
	}
	Stream s; bool pcm = false, cap = false;
	bool ok = sofCaptureStart(s, &pcm, &cap);
	CHECK("L04 start: host params, PCM_PARAMS, controls, host DMA, then TRIG_START",
	      ok && pcm && cap && s.str() == "hwParams,pcmParams,restoreControls,hostDmaStart,trigStart");
	s.calls.clear();
	ok = sofCaptureStart(s, &pcm, &cap);
	CHECK("L04 start while running: nothing sent", ok && s.calls.empty());
	sofCaptureStop(s, true, &pcm, &cap);
	CHECK("L04 stop: TRIG_STOP first, then host DMA, then PCM_FREE", !pcm && !cap && s.str() == "trigStop,hwStop,pcmFree");
	s.calls.clear();
	sofCaptureStop(s, true, &pcm, &cap);
	CHECK("L04 second stop: no IPC (only the host DMA is stopped again)", s.str() == "hwStop");
	s.calls.clear();
	ok = sofCaptureStart(s, &pcm, &cap) && (sofCaptureStop(s, true, &pcm, &cap), true) && sofCaptureStart(s, &pcm, &cap);
	CHECK("L04 start/stop/start: same sequence every time",
	      ok && s.str() == "hwParams,pcmParams,restoreControls,hostDmaStart,trigStart,trigStop,hwStop,pcmFree,"
				 "hwParams,pcmParams,restoreControls,hostDmaStart,trigStart");
}

static void watchdog()
{
	const UInt32 gap = 10000, max = 5;
	const uint64_t ms = 1000000ULL;
	UInt32 wait;
	CHECK("L07 first freeze: restart now", sofWatchDecide(1000 * ms, 0, 0, max, gap, &wait) == kSofWatchRun);
	CHECK("L07 freeze 3 s after a restart: postponed, not dropped",
	      sofWatchDecide(13000 * ms, 10000 * ms, 1, max, gap, &wait) == kSofWatchPostpone && wait == 7001);
	CHECK("L07 ... and runs when the cooldown is over",
	      sofWatchDecide(20001 * ms, 10000 * ms, 1, max, gap, &wait) == kSofWatchRun);
	/* a stream of freezes: every one is either run or postponed until the budget ends, never lost */
	uint64_t now = 1 * ms, last = 0; UInt32 runs = 0, lost = 0;
	for (int i = 0; i < 1000 && runs < max; i++, now += 777 * ms) {

		switch (sofWatchDecide(now, last, runs, max, gap, &wait)) {
		case kSofWatchRun: runs++; last = now; break;
		case kSofWatchPostpone: if (wait == 0 || wait > gap + 1) lost++; break;
		case kSofWatchLimit: lost++; break;
		}
	}
	CHECK("L07 repeated freezes: bounded retries, none dropped while budget is left", runs == max && lost == 0);
	CHECK("L08 budget used up: limit, no further restart",
	      sofWatchDecide(999999 * ms, 1 * ms, max, max, gap, &wait) == kSofWatchLimit);
	CHECK("L08 budget used up even in cooldown: limit, not postpone",
	      sofWatchDecide(10001 * ms, 10000 * ms, max, max, gap, &wait) == kSofWatchLimit);
}

struct Rule { UInt16 vendor, device, subVendor, subDevice; UInt8 revision, flags; UInt16 profile; };

static void matching()
{
	const UInt16 V = 0x8086, D = 0x51c8;
	const Rule cat[] = {			/* what the catalog generates: HP rule + generic candidate */
		{ V, D, 0x103c, 0x8977, 0, 1, 1 },
		{ V, D, 0, 0, 0, 0, 0 },
	};
	UInt32 p = 99;
	CHECK("16.2 reference machine: the subsystem rule wins over the generic one",
	      sofBestMatch(cat, 2, 2, V, D, 0x103c, 0x8977, 1, &p) == 1 && p == 1);
	CHECK("16.2 other subsystem: falls back to the generic (candidate) profile",
	      sofBestMatch(cat, 2, 2, V, D, 0x1028, 0x0b1a, 1, &p) == 1 && p == 0);
	CHECK("V15 unknown device: no profile, SOF is not started", sofBestMatch(cat, 2, 2, V, 0xa0c8, 0, 0, 0, &p) == 0);
	CHECK("V15 IPC4 device id: no profile", sofBestMatch(cat, 2, 2, V, 0x7f50, 0x17aa, 0x3e17, 0, &p) == 0);
	const Rule amb[] = { { V, D, 0, 0, 0, 0, 0 }, { V, D, 0, 0, 0, 0, 1 } };
	CHECK("V13 two equally specific rules, two profiles: ambiguous", sofBestMatch(amb, 2, 2, V, D, 1, 2, 0, &p) == 2);
	const Rule same[] = { { V, D, 0, 0, 0, 0, 0 }, { V, D, 0, 0, 0, 0, 0 } };
	CHECK("two rules for the same profile: not ambiguous", sofBestMatch(same, 2, 1, V, D, 1, 2, 0, &p) == 1 && p == 0);
	const Rule rev[] = { { V, D, 0, 0, 0, 0, 0 }, { V, D, 0, 0, 4, 2, 1 }, { V, D, 0x103c, 0x8977, 0, 1, 2 } };
	CHECK("revision rule beats the generic one", sofBestMatch(rev, 3, 3, V, D, 0x1028, 1, 4, &p) == 1 && p == 1);
	CHECK("... and loses to a subsystem rule", sofBestMatch(rev, 3, 3, V, D, 0x103c, 0x8977, 4, &p) == 1 && p == 2);
	CHECK("... and does not match another revision", sofBestMatch(rev, 3, 3, V, D, 0x1028, 1, 5, &p) == 1 && p == 0);
	const Rule bad[] = { { V, D, 0, 0, 0, 0, 7 } };
	CHECK("rule pointing past the profile table is ignored", sofBestMatch(bad, 1, 2, V, D, 0, 0, 0, &p) == 0);
}

int main()
{
	matching();
	topology();
	capture();
	watchdog();
	std::printf("\n%d passed, %d failed\n", pass, failed);
	return failed != 0;
}
