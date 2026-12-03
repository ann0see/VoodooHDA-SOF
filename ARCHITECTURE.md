# Architecture: one driver, many laptops

**English** | [Türkçe](ARCHITECTURE.tr.md)

How the SOF part of this VoodooHDA fork is meant to grow past the one laptop it was written on, without a driver per laptop. Goal: **a backend per platform, one copy per firmware, a shared template per topology, and only the exceptions a device really needs.** The second validated device is the real test of this design; until then only the HP ProBook 440 G9 is `reference-tested`.

The practical steps for a new laptop are in [ADDING-HARDWARE.md](ADDING-HARDWARE.md).

## Layers

```text
PCI ID + subsystem + revision           (NHLT signature: checked in user space)
                 |
                 v
        profile match (kernel, read-only tables)
                 |
    +------------+-------------+
    |            |             |
 platform     firmware      topology + capture format
 (backend)    (one blob)    (named operations, controls)
    |            |             |
    +------------+-------------+
                 |
                 v
   shared SOF core: DMA, IPC, boot, capture, recovery, watchdog, D0i3, SofHealth
                 |
                 v
   CoreAudio engines, RNNoise, near-voice gate
```

## Data: `sof/profiles.json` (schema 2)

| Part | Says | Checked by `sof/profile_tool.py` |
|---|---|---|
| `platforms` | backend (`ipc3-cavs`), candidate PCI IDs, capture modes, allowed quirks | backend implemented, PCI IDs unique, capture modes = what the driver is built for, quirks known |
| `firmware` | file, IPC, version, ABI, platforms | SHA-256 against `SHA256SUMS`; version and ABI read from the blob's extended manifest; no blob twice |
| `topologies` | IPC3 message list, operations `init` / `pcm_params` / `trigger_start` / `trigger_stop` / `pcm_free` / `teardown`, controls `switch` / `volume` | command words, sizes, operation order and shape, resource IDs (every connect, control, trigger and free names something init created; teardown frees all of it once), no topology twice |
| `profiles` | match rules (PCI + optional subsystem / revision), platform, firmware, topology, capture, NHLT signature, quirks, status, tested features | references, capture is a platform mode, rule conflicts, `reference-tested` needs a test record |
| `unsupported` | PCI IDs refused on purpose, with the reason | not claimed by any platform |

The build snapshots every file in `SHA256SUMS`, runs the checks, embeds each firmware blob once and generates read-only C++ tables (`sof_profiles.cpp`). The kernel never parses JSON and never loads files. `build/VoodooHDA.kext.build-info` and the kext's `VoodooSofCatalog` Info.plist key record the catalog hash, profiles, blobs, topologies and capture modes; `SOF_PROFILES=a,b ./build-kext.sh` builds a kext with only those profiles.

## Matching (kernel)

1. A PCI ID in `unsupported`: SOF off, the reason is logged and published.
2. Otherwise the most specific matching rule wins (a subsystem and a revision each add specificity). Two equally specific rules that pick different profiles: **ambiguous**, SOF off.
3. No rule but a platform's PCI ID: **no validated profile**, SOF off.
4. The profile's backend, capture format and firmware size must be what the build was made for.
5. A `candidate` profile is only used with the boot-arg `-voodoosofcandidate`.

The result is published as `SofMatch` (`MatchState`, `Reason`, `Profile`, `SchemaVersion`) on the VoodooHDA device, also when SOF stays off. Once chosen, the profile never changes for that boot; recovery and the watchdog use the same one. The HDA codec path keeps working in every case.

| Case | Decision |
|---|---|
| New brand, same PCI ID, same DMIC/ABI/topology | add a profile (or a rule) that points to the existing data; test, then `reference-tested` |
| Same PCI ID, different DMIC config | its own topology (and NHLT signature), its own subsystem rule |
| Same PCI ID, no or unreadable NHLT | only an explicitly validated model profile |
| Different PCI ID, same backend | its own platform entry after the platform was checked |
| Same model, new BIOS / NHLT | compare the signature (`nhlt_parse.py --diff`), re-test if it changed |
| ACE / IPC4 | `unsupported` until a separate backend exists |
| Fits several profiles | ambiguous, nothing is tried |

## States

| Plan state | In the driver |
|---|---|
| UNMATCHED / MATCHED / VALIDATED | `SofMatch.MatchState` |
| INITIALIZING / READY | firmware boot + topology `init` (`SofHealth.State` = `idle`, `idle-d0i3`) |
| CAPTURING / IDLE | `capturing` / `idle`, `idle-d0i3` |
| RECOVERING | watchdog / `recoverDsp` (counters `WatchdogRestarts`, `Recoveries`, `RecoveryAttempts`) |
| FAILED / SOF_DISABLED | `dsp-down`, `ipc-broken`, `LastError`; SOF stays off until the next boot after the budget |

Invariants: nothing writes to the DSP before a profile matched; one platform and one firmware per DSP instance; recovery never switches profile, firmware or topology; a partial topology init is freed exactly as far as it got (each free knows the init message that created its resource); no control is sent while IPC is broken; an unsupported profile never gets the reference configuration as a fallback.

The order of the lifecycle steps and their undo paths are in `tranc/VoodooHDASofLogic.h` (no IOKit), used by the driver and by the mock tests.

## Tests

| Where | What | Plan |
|---|---|---|
| `tests/test-profile-tool.sh` | golden reference profile (independent check against the old fixed indices), every catalog rule, determinism, selection, manifest, compare, matrix | 20.1 V01–V20 |
| `tests/test-sof-logic.sh` | the driver's lifecycle code against a failing mock: partial init/teardown, start/stop and undo, watchdog cooldown and budget, rule matching | 20.2 L01–L04, L07, L08 |
| `tests/test-nhlt.sh` | NHLT bounds, signature stable under irrelevant changes, relevant changes reported | V14, V16, V17 |
| `tests/test-replay-tool.sh` | the reference recording's original contract | V01 |
| real hardware, `tools/sof-test/stress.sh` | boot, capture, both devices, mute/volume, long capture, D0i3, watchdog; L05 (two engines), L06 (stop during recovery), L09 (health) need IOKit and are checked here | 20.3 |

Mock and CI results are never reported as hardware results.

## Decisions (ADR)

| | Decision | Why not the alternative |
|---|---|---|
| ADR-01 | static IPC3 tables, several profiles | a full dynamic SOF topology interpreter would put the working driver at risk |
| ADR-02 | firmware deduplicated by content | one blob per laptop repeats ~513 KiB for nothing |
| ADR-03 | platform backend and firmware are separate | the same IPC protocol does not mean the same registers, boot and power handling |
| ADR-04 | match on validated hardware data | a brand name or one PCI ID can be wrong |
| ADR-05 | catalog checked at build time, typed tables in the kernel | a JSON reader in the kernel is attack surface and upkeep |
| ADR-06 | data normalized and compared in user space | probing unknown firmware or topology in the kernel is not reliable |
| ADR-07 | one capture format for now | a format change touches DMA, PCM, CoreAudio and RNNoise together |
| ADR-08 | ACE / IPC4 is a separate future backend | IPC4 is not IPC3 with other command numbers |

## Not done on purpose

No claim that every SOF machine works; no automatic fallback to an unknown register layout or firmware; signed firmware is never modified; data sent in by others goes in as `candidate` and only after review. Still open, because they need a second device or new hardware: a second validated profile (plan PR-08), new IPC3 platforms such as Tiger/Raptor Lake (PR-11), other capture formats and topologies (PR-12), and an ACE/IPC4 backend (PR-13).
