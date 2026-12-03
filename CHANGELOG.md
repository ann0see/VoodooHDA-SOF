# Changelog

**English** | [Türkçe](CHANGELOG.tr.md)

## 3.6.9-sof5 (2026-12-03), experimental

Tested on the HP ProBook 440 G9 with the final build: the profile matches by subsystem, the firmware ABI check passes, the topology loads completely, and `tools/sof-test/stress.sh` (which no longer reports OK when it cannot check) ran 179 recordings with no failures and no watchdog, stall or IPC-timeout counts. The catalog, matching, NHLT and lifecycle code are also covered by 122 user-space tests. No second laptop has been tested yet.

### Changed (multi-device groundwork, plan v2 PR-01…07)
- **Profile catalog** `sof/profiles.json`: firmware, topologies and devices are data now, not code. The driver picks one validated profile at start by PCI ID (none, or an ambiguous match: SOF stays off) and never switches; firmware, topology operations, controls and capture format all come from it. A `candidate` profile is only used with `-voodoosofcandidate`. `SofHealth` shows Profile, ProfileStatus, Platform, Firmware and Topology.
- The fixed replay indices are gone: the topology is cut into named operations (`init`, `pcm_params`, `trigger_start`, `trigger_stop`, `pcm_free`, `teardown`) and controls (`switch`, `volume`). For the HP ProBook 440 G9 they are exactly the old #0-19, #20, #21, #22, #23, #24-31 and #9/#10, and the generated message table is byte-identical to before.
- `sof/profile_tool.py` checks the catalog at build time (references, IPC3 command words and sizes, operation shapes, teardown vs. init, duplicate firmware/topology content, ambiguous PCI matches, IPC4 and unsupported capture formats refused, SHA-256) and generates the tables; each firmware blob is embedded once. `build-info` lists the catalog, profiles, firmware and topologies. `tests/test-profile-tool.sh` (46 tests) pins the reference profile to a golden file and checks it independently against the old indices.
- The capture format has one source (`SOF_DMIC_*`, frame size derived and checked at compile time).

### Changed (plan v2 PR-09/10, sections 15-23)
- **Catalog schema 2:** platforms (backend, candidate PCI IDs, capture modes incl. ring/period, allowed quirks), firmware version and ABI checked against the blob's manifest, match rules with optional subsystem and revision, an NHLT signature per profile, tested features, and an `unsupported` list (Meteor/Arrow/Lunar Lake: the boot log says why). Resource IDs are checked: every connect, control, trigger and free must name something init created, and teardown must free all of it once.
- **Behaviour change:** the HP ProBook 440 G9 profile now matches its subsystem (`103c:8977`). Other Alder Lake-P laptops (`51C8`) get the same data as a `candidate` profile, used only with `-voodoosofcandidate`.
- The driver checks the firmware ABI at FW_READY, frees a partly created topology only as far as it was created, and publishes `SofMatch` (why SOF is used or not, also when it stays off) and more `SofHealth` fields (Backend, FirmwareABI, CaptureFormat, MatchState, SchemaVersion, RecoveryAttempts).
- The lifecycle order and undo steps (topology init/teardown, capture start/stop, watchdog decisions, rule matching) are in `tranc/VoodooHDASofLogic.h`, used by the driver and by `tests/test-sof-logic.sh` (30 mock tests).
- `nhlt_parse.py` rewritten: bounds-checked, versioned JSON, a normalized DMIC signature and `--diff`; it no longer misreads newer tables by one byte per endpoint. `tests/test-nhlt.sh` (20 tests).
- `profile_tool.py`: `compare` (a capture from another laptop against the catalog, always `CANDIDATE_NOT_VALIDATED`), `matrix` (support table in the README), `manifest`; `SOF_PROFILES=... ./build-kext.sh` builds a kext with only those profiles; the kext carries its manifest in Info.plist (`VoodooSofCatalog`), CI compares it with the catalog. 72 catalog tests.
- [ADDING-HARDWARE.md](ADDING-HARDWARE.md): what laptop owners do (generation, candidate profile, Linux data, issue, test) and how a profile is written, checked and promoted.
- Docs: [ARCHITECTURE.md](ARCHITECTURE.md) (design, matching, states, invariants, ADRs), supported-hardware table, the "another laptop" issue template asks for exactly the matching data, a pull request template.

### Fixed
- Watchdog: a frozen capture reported during the 10 s cooldown was dropped, and since an engine reports a freeze once per capture generation, the mic could stay silent. The restart is now postponed to the end of the cooldown (still at most 5 per boot).
- `tools/sof-test/stress.sh` could report OK when it could not check: an unreadable kernel log, failing `sofctl` calls, unreadable SofHealth counters or lost results now count as problems, and rising watchdog/stall/IPC-timeout counters too.

## 3.6.9-sof4 (2026-12-02), experimental

Tested on the HP ProBook 440 G9: the watchdog brought a frozen capture back in 0.8 s and an IPC failure in 0.2 s, and a stress run of 179 recordings had no failures and no false watchdog restarts. The near-voice gate is new: it was checked on synthetic signals and is off by default. The installer's no-KDK path is covered by the hermetic tests.

### Added
- **Near-voice gate** on "Internal Microphone (Noise Reduction)": a downward expander after RNNoise. Speech below a threshold (−20…−70 dBFS, block RMS) is turned down 1:3, at most −30 dB, with a 250 ms hold so word endings are not cut; your own voice close to the mic passes unchanged. Off by default. Registry: `SofNearGate` (0 = off, N = −N dBFS) and `SofSpeechLevel` (recent speech peak, −M dBFS).
- SofMicBar: "Turn down distant voices" slider with the live speech level next to it.

### Fixed
- `install/install-kext.sh` rolled back every install on Macs without a KDK for their macOS build: `kmutil install --update-all` then stops with "Missing Developer Kit" (exit 71), even though macOS rebuilds the auxiliary collection itself once the kext is allowed. That case now waits for approval (exit 2) like an approval request; `--finish` checks that the collection was rebuilt after the install, and a rollback no longer fails on it. The kmutil log file name is random again.

### Added (stability)
- **Watchdog:** if the capture position freezes for 500 ms while recording, or IPC breaks while someone records, the driver restarts the DMIC stream by itself on its own workloop: first only the stream, then a full DSP reboot if needed (at most 5 restarts per boot, 10 s apart). The engines re-anchor their time stamps and the noise reduction starts fresh, so the recording continues instead of staying silent until the app restarts it.
- **Health counters:** `SofHealth` on the VoodooHDA device (state, boot time, IPC timeouts/errors, D0i3 entries/exits, capture starts, recoveries, stalls, watchdog restarts, last error); `sofctl status` prints it.
- `tools/sof-test/stress.sh`: a few minutes of open/close, concurrent, overlapping and cold-start recordings, mute/NR changes and D0i3 cycles, then a kernel log check. `sofctl test stall|ipc` injects faults (only with `-voodoosofdbg`).

### Changed (shell scripts, after an audit)
- `install/install-kext.sh`: install lock (a second run stops), journal + `--recover` for a crash or power loss in the middle of the swap, rollback that is checked against the backup and reports failure honestly (exit 3), backups in a unique directory with the home folder taken from the directory service (no `eval`), stricter checks of the source (plist, Mach-O x86_64, signature, no symlinks), permissions 755/644 and only the quarantine flag removed, `--dry-run`, `--help` and documented exit codes. The approval case only matches clear approval messages.
- `install/install-sofmicbar.sh`: same pattern (checks, staging, verified swap, rollback, lock); quits only the invoking user's copy and starts the app as that user; finds the app next to itself in `SofMicBar.zip`; `--no-launch`.
- `sof/linux-capture/sof-trace.sh`: no longer clears the kernel log, puts back exactly the debug settings it changed (also on Ctrl-C), does not overwrite a modprobe file it did not write, validates the recording (48 kHz/2 ch/16 bit), writes a `MANIFEST.txt` and exits 2 when the capture is `PARTIAL`; `--pci`, `--dmic`, `--no-audio`, `status`.
- `build-kext.sh`: checks tools and inputs before deleting anything, embeds a private snapshot of the SOF data it checked, validates `ipc-replay.json` against the driver's fixed indices, fails on `codesign`/`nm` errors, and only replaces `build/VoodooHDA.kext` with a fully checked kext. The kext it builds is byte-identical to before.
- SofMicBar/test-tool/icon build scripts build into a temp dir and replace their output only when it checks out; the test tools are built for x86_64 like the rest.
- CI: `bash -n` and ShellCheck on every script, hermetic tests for both installers (macOS `/bin/bash` 3.2) and the Linux capture script, release-layout zips with a SHA-256 list.

### Changed (second audit)
- `install/install-kext.sh`: `--recover` never deletes a kext it cannot account for (before, a lock without a journal made it remove the installed kext); unclear states stop with exit 3 and leave every file in place. The journal is versioned and must be on disk before the first rename. Approval is a real pending state: the previous kext stays until `--finish` (or `--recover`). Recovery takes the lock atomically (pid + process start time), the target is examined only with the lock held, the rollback rebuilds the collection only after the files are verified, and the backup used for recovery lives in `/Library/Application Support/VoodooHDA-SOF/backups` (root only), with a copy in `~/VoodooHDA-backup`. 41 tests.
- `install/install-sofmicbar.sh`: `--recover` after a crash, verified restore with exit 3 when it cannot be verified. 16 tests.
- `sof-trace.sh`: dynamic debug is put back per callsite (callsites that were already on stay on), a failed restore makes the capture `PARTIAL`, firmware copy/decompress errors are caught, PipeWire records into a directory the user can write, the WAV check reads the PCM data, a lock prevents two collects. 22 tests.
- `build-kext.sh`: the replay contract (all 32 types, command words, patched sizes) is in `sof/replay_tool.py` with its own tests; publishing keeps the previous kext outside the work dir and puts it back on failure; `build/VoodooHDA.kext.build-info` records SDK, clang, hashes. App, test-tool and icon builds publish the same way.

## 3.6.9-sof3 (2026-11-30), experimental

Tested on the HP ProBook 440 G9: restarts take about 24 s again (the d17 test build needed 86 s), and the controller comes out of reset on the first try.

### Fixed
- **Install instructions:** the README called OpenCore injection the usual way. OpenCore cannot inject VoodooHDA on macOS 11+ (`OC: Prelinked injection VoodooHDA.kext - Invalid Parameter`), because IOAudioFamily is in the system kernel collection, not in the boot one. The kext has to go into `/Library/Extensions`. `install/install-kext.sh` now also takes the kext path, for release zips.
- The controller sometimes stayed in reset after a warm restart (no audio device at all). The reset now leaves D0i3 first, turns off misc. clock gating across it and retries a stuck reset.
- The DSP is powered down at restart/shutdown (registers only).
- If core 0 is still powered at boot (panic, forced power-off), it is reset first instead of giving up.
- If the DSP stops answering, IPC stops and the next capture start reboots the DSP (at most 3 times per boot).
- The noise-reduction device denoises long reads too, and buffer-wrap time stamps survive a late position poll.

### Changed
- `install/install-kext.sh` is safer: it verifies the backup file by file, stages the new kext on the same volume and swaps it in by rename, and rolls back by itself if `kmutil` fails or the run is interrupted. It also finds a kext next to itself, so it is now included in the release zips.
- `install/install-sofmicbar.sh` takes the app path, for `SofMicBar.zip`.

## 3.6.9-sof2 (2026-11-28), experimental

### Fixed
- **DSP boot failed on some cold boots** (`ROM halted`, `ROM_STATUS 80000003`): the ROM needs DEVC (0x78) bit 11 NSNPEN set while it loads the firmware. The kext used to restore the value the firmware/BIOS left there, but on the test machine that value changed from 1 to 0, so the microphone disappeared. NSNPEN is now set for the boot window regardless; a `note: firmware left DEVC NSNPEN=0` line shows when this happens.
- **Noise-reduction device stuttered and crackled in some apps** (seen in Google Meet in Brave): browsers often restart their audio IO or read the same part of the buffer twice. The NR engine treated that as a jump, reset RNNoise and inserted a short silence. Each read is now checked against the DMA write position. Repeated reads get the already denoised audio, small gaps are denoised as well, and only a real big jump skips ahead (with a pre-roll, no reset). The stop log shows the skip and re-read counters.

### Changed
- The firmware download is retried up to 3 times if the ROM halts.
- The code-loader and ICCMAX DMA buffers are allocated below 4 GB.

## 3.6.9-sof1 (2026-11-25), experimental

The first public version of the Intel SOF DMIC support. It is based on VoodooHDA Release368. Tested only on an HP ProBook 440 G9 (Alder Lake-P, 8086:51C8) with macOS Tahoe 26.7.

### Added
- **SOF DSP boot** from VoodooHDA, gated by `-voodoosof`. It powers up core 0 and runs ROM init, then loads the signed firmware (sof-bin v2.2 `sof-adl.ri`) through the HDA code-loader DMA and waits for `FW_READY` (IPC3). The sequence is a port of the Linux SOF Intel driver. Everything is polled, so VoodooHDA's interrupt path is not touched.
- **DMIC pipeline** set up by replaying the IPC3 messages Linux sends for `sof-hda-generic-2ch.tplg`.
- **"Internal Microphone"**: a CoreAudio input device, 48 kHz, 2 ch, 16 bit. Its samples come straight from the DMIC host DMA ring.
- **Input level and mute**: the System Settings slider (−50…+20 dB) controls the DSP volume component, and mute uses the DSP switch.
- **"Internal Microphone (Noise Reduction)"**: a second device on the same stream. It applies a 90 Hz high-pass, RNNoise v0.1.1 (running in the kernel) and a −1 dBFS limiter. Its strength can be changed live (0–100 %). Both devices can be used at the same time.
- **SofMicBar**, a menu bar app: noise-reduction strength slider, mute toggle, the global shortcut ⌃⌥M, start at login, and Turkish/English UI.
- **Idle power saving**: the DSP enters D0i3 5 s after the last capture stops and wakes in about 7 ms.
- **Boot arguments**: `voodoosofnr=0|1|2`, `voodoosofpm=0`, `-voodoosofdbg`, `voodoosofstep=1..4`.
- **Build**: `build-kext.sh` builds with the Command Line Tools only. `SOF_LANG=tr` gives Turkish device names.
- **Tools**: `sof/linux-capture/` captures the IPC sequence on Linux for another laptop. `tools/sof-test/` (`rec`, `sofctl`) is for testing.

### Known issues
- Sleep/wake is untested and the DSP is not reloaded after S3.
- On a cold start, the first ~15–70 ms of a recording are silent.
- Only PCI ID 0x51C8 and the 2-channel DMIC topology are supported.
