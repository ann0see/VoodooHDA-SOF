# SOF data embedded in the kext

**English** | [Türkçe](README.tr.md)

`build-kext.sh` builds the SOF part of `VoodooHDA.kext` from the **profile catalog** `profiles.json`. Every file in `SHA256SUMS` is copied into a private snapshot and checked first; `profile_tool.py` then checks the catalog and writes the driver's read-only tables. Each firmware blob is embedded once, however many profiles use it.

| Catalog part | What it says |
|---|---|
| `platforms` | a DSP family the driver has a backend for (`ipc3-cavs`): candidate PCI IDs, capture modes, allowed quirks |
| `firmware` | one entry per signed blob: file, IPC protocol, version and ABI (checked against the blob), platforms it was validated on |
| `topologies` | one IPC3 message list (`ipc-replay.json`) cut into named operations: `init`, `pcm_params`, `trigger_start`, `trigger_stop`, `pcm_free`, `teardown`, plus the `switch`/`volume` controls |
| `profiles` | a device: match rules (PCI ID, optionally subsystem and revision), platform, firmware, topology, capture format, NHLT signature, quirks, status (`reference-tested` or `candidate`) and the tested features |
| `unsupported` | PCI IDs refused on purpose (Meteor Lake and newer), with the reason the driver logs |

`profile_tool.py check` refuses, among others: unknown keys, missing references, IPC4, a backend the driver does not have, any capture format other than the one the driver is built for, firmware whose version or ABI differs from the catalog, wrong IPC3 command words or sizes, operations out of order or with gaps, resource IDs that nothing created (connects, controls, triggers, frees), a teardown that does not free everything init creates exactly once, the same firmware or topology content twice, and rules that select two different profiles. The driver picks the most specific matching profile at start (or none: then SOF stays off) and never switches. `tests/test-profile-tool.sh` covers these rules and pins the reference profile to `tests/golden/hp-probook-440-g9.txt`. The design is in [../ARCHITECTURE.md](../ARCHITECTURE.md).

| File | What it is | Source / licence |
|---|---|---|
| `firmware/sof-adl.ri` | Intel-signed Sound Open Firmware for Alder Lake (SOF 2.2.0, IPC3, ABI 3:22:1) | [thesofproject/sof-bin](https://github.com/thesofproject/sof-bin) `v2.2.x/sof-v2.2/intel-signed/sof-adl.ri`, unmodified (git blob `7f5246dd…`). Licence: `firmware/LICENCE.Intel` (BSD-3-Clause and others; redistribution permitted) |
| `profiles.json` | The profile catalog (see above) | this repository |
| `ipc-replay.json` | The IPC3 messages Linux sends after the firmware boots, with their payloads: topology `sof-hda-generic-2ch.tplg` (sof-bin `sof-tplg-v2.2.1`), DMIC DAI config, PCM params and so on | Captured on an HP ProBook 440 G9 running Linux 6.x with `linux-capture/sof-trace.sh`, then converted with `linux-capture/sof_ipc_extract.py` |

The kext boots the firmware, then sends the topology's `init` operation (#0–19 in the reference: pipeline, components, DMIC DAI config). It sends `pcm_params`, `trigger_start`, `trigger_stop` and `pcm_free` (#20–23) on every capture start and stop, with the DMA addresses patched in. `teardown` (#24–31) frees the topology at unload.

## Another laptop

The step-by-step path for laptop owners and for whoever writes the profile: [../ADDING-HARDWARE.md](../ADDING-HARDWARE.md). Below are the technical details for this directory.

The replay contains the DMIC configuration (PDM clocks, number of microphones, …) that Linux derived for **this** machine. It works on laptops with the same setup: Alder Lake, HDA codec plus a 2-channel DMIC on the DSP, and `sof-hda-generic-2ch.tplg` under Linux. For anything else:

1. Boot Linux on the laptop and make sure the internal mic works there with SOF.
2. Run `sudo bash linux-capture/sof-trace.sh setup`, reboot, then run `sudo bash linux-capture/sof-trace.sh collect`. If your controller or DMIC device differ, pass `--pci` (`lspci -D`) and `--dmic` (`arecord -l`); `--help` lists all options. The output folder has a `MANIFEST.txt`; use it only if it says `COMPLETE` (exit code 0). `PARTIAL` (exit code 2) lists what is missing. `collect` puts the debug settings it changes back and does not clear the kernel log; `cleanup` removes the modprobe option again. The folder contains your kernel log, ACPI tables and a short mic recording, so look through it before you share it.
3. Run `python3 -I linux-capture/sof_ipc_extract.py ~/sof-ref/trace-*/dmesg-trace.txt ipc-replay.json`.
4. Compare it with the catalog: `python3 -I profile_tool.py compare profiles.json ../tranc/VoodooHDASof.h ipc-replay-new.json --nhlt-signature $(python3 -I linux-capture/nhlt_parse.py ~/sof-ref/trace-*/firmware/NHLT.aml --signature)`. If it says `MATCHES_TOPOLOGY`, the new device only needs a profile (with a subsystem rule) that points to the existing topology and firmware. If the shape is the same but messages differ, add a topology entry with its own file and operations (`ops`, `controls`); no driver code changes. The result is always `CANDIDATE_NOT_VALIDATED`: only a test on the machine changes that.
5. Add the profile with `"status": "candidate"`, update `SHA256SUMS` (`shasum -a 256 firmware/sof-adl.ri firmware/LICENCE.Intel ipc-replay.json profiles.json > SHA256SUMS`, plus any new file) and run `python3 -I profile_tool.py check profiles.json ../tranc/VoodooHDASof.h`. Only a test on the real machine makes it `reference-tested`.

Other platforms (Tiger Lake `sof-tgl.ri`, Raptor Lake) need their own firmware entry and a platform the driver implements; `profile_tool.py` refuses platforms it does not know. They are untested. Meteor Lake and newer (ACE, IPC4) need a separate backend and are refused.

`linux-capture/nhlt_parse.py` decodes the ACPI NHLT table, which shows the DMIC endpoints the BIOS declares.
