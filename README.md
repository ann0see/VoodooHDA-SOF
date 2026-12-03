# VoodooHDA + Intel SOF DMIC (experimental)

<p align="center"><img src="docs/logo.svg" width="160" alt="VoodooHDA SOF logo: a voodoo doll holding a microphone"></p>

**English** | [Türkçe](README.tr.md)

This fork of [VoodooHDA](https://github.com/CloverHackyColor/VoodooHDA) makes the **built-in digital microphone (DMIC) of recent Intel laptops** work on macOS (Hackintosh).

On Alder Lake and other recent Intel laptops, the internal microphones are not on the HDA codec. They sit behind the audio DSP (Intel cAVS / Sound Open Firmware). AppleALC and stock VoodooHDA cannot see them, so the internal mic simply does not exist on macOS. This fork boots Intel's SOF firmware on the DSP from inside VoodooHDA, sets up the DMIC pipeline the same way Linux does, and publishes the microphone as a normal CoreAudio input device.

> **Status: experimental.** It has been developed and tested on a single machine: an **HP ProBook 440 G9 (Alder Lake-P, PCI 8086:51C8) on macOS Tahoe 26.7**. On that machine it records with the same quality as Linux. Anything else is untested. This is a kernel extension, so a bug can cause a kernel panic. Keep a working EFI/kext to fall back on.

## Features

- **Internal Microphone**: the DMIC pair, 48 kHz, 2 ch, 16 bit. The input volume slider in System Settings works (−50…+20 dB, DSP gain), and mute works too.
- **Internal Microphone (Noise Reduction)**: a second input device on the same stream. It applies a 90 Hz high-pass, [RNNoise](https://github.com/xiph/rnnoise) (running in the kernel, about 1–2 % of one core), and a −1 dBFS limiter. Both devices can be used at the same time, and their level and mute stay in sync. An optional **near-voice gate** after RNNoise turns down speech that is quieter than a threshold, such as people talking at the other end of the room, while your own voice close to the mic passes unchanged.
- **SofMicBar**: a menu bar app with a live noise-reduction strength slider (0–100 %), a "Turn down distant voices" slider that shows your current speech level so you can set the threshold just below it, and a mute toggle (macOS has no input mute button). The global shortcut **⌃⌥M** (Control-Option-M) mutes and unmutes from any app and can be turned off in the menu. It can start at login.
- **Idle power saving**: 5 s after the last recording stops, the DSP goes into D0i3. It wakes in about 7 ms when an app starts recording.
- **Self-healing**: if the microphone stops delivering audio while an app records (the capture position freezes for 500 ms), or the DSP stops answering, the driver restarts the stream by itself. It first restarts only the stream and, if that fails, reboots the DSP. The app keeps recording after a short gap instead of getting silence until it is restarted. This happens at most 5 times per boot, 10 s apart.
- **Robust restarts**: the DSP is powered down at restart and shutdown, and a controller left in a bad state by a warm reboot, a panic or a forced power-off is reset before the firmware boots.
- **Health counters**: `sofctl status` (or `ioreg -l -w0 | grep SofHealth`) shows the driver state, boot time, IPC timeouts, D0i3 entries and exits, recoveries, watchdog restarts and the last error. See [Checking that it works](#checking-that-it-works).
- The existing VoodooHDA features (HDA codec, speakers, headphones, jack mic) are unchanged. Without the `-voodoosof` boot-arg, none of the SOF code runs.

## Not supported / known issues

- **Sleep/wake is untested.** The test machine runs with sleep disabled. After S3, the DSP will most likely need a firmware reload, which is not implemented.
- **Other laptops**: the DMIC setup is replayed from a Linux capture made on the test machine. See [Helping with another laptop](#helping-with-another-laptop). Meteor Lake and newer are not supported (see [Which Intel generations](#which-intel-generations)).
- On a cold start, the first ~15–70 ms of a recording are silent while the DMIC warms up.
- The Xcode projects in `tranc/` were not updated. Build with `build-kext.sh`.

## Requirements

- An Intel HDA controller with the cAVS DSP enabled and a matching profile in `sof/profiles.json` (see [Supported hardware](#supported-hardware)). Without one SOF stays off and VoodooHDA works as usual; `ioreg -l -w0 | grep SofMatch` says why.
- A firmware/BIOS that leaves the DSP visible. If Linux uses `snd_sof_pci_intel_tgl` for audio on your machine, the DSP is visible.
- To build: Xcode Command Line Tools (`xcode-select --install`). Xcode itself is not needed.

## Supported hardware

Generated from `sof/profiles.json` (`python3 -I sof/profile_tool.py matrix sof/profiles.json tranc/VoodooHDASof.h`):

| Device | PCI / subsystem | Status | Firmware (ABI) | macOS | capture | noise reduction | mute volume | two inputs | long capture | d0i3 | sleep wake | noise gate |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| Other Alder Lake-P laptops (2-ch DMIC) | 8086:51c8 | candidate | 2.2.0 (3:22:1) | - | - | - | - | - | - | - | - | - |
| HP ProBook 440 G9 | 8086:51c8 subsystem 103c:8977 | reference-tested | 2.2.0 (3:22:1) | 26.7.3 | yes | yes | yes | yes | yes | yes | no | experimental |
| - | 8086:7e28 | unsupported | - | - | - | - | - | - | - | - | - | - |
| - | 8086:7f50 | unsupported | - | - | - | - | - | - | - | - | - | - |
| - | 8086:a828 | unsupported | - | - | - | - | - | - | - | - | - | - |

- **reference-tested:** tested on that machine with the features marked `yes`.
- **candidate:** same platform and data as a tested machine, not tested on yours. Used only with the boot-arg `-voodoosofcandidate`. Other Alder Lake-P laptops (`51C8` with another subsystem ID) are in this group; before this release they got SOF without it. If it works for you, please open a "Support for another laptop" issue so your laptop can get its own profile.
- **unsupported:** refused on purpose; the boot log says why.

How to add a laptop: [ADDING-HARDWARE.md](ADDING-HARDWARE.md). How matching works: [ARCHITECTURE.md](ARCHITECTURE.md).

## Which Intel generations

| Generation | DSP / IPC | Status |
|---|---|---|
| Alder Lake (12th gen), e.g. PCI `51C8` | cAVS 2.5, IPC3 | **works** on the test machine |
| Tiger Lake, Raptor Lake | cAVS 2.5, IPC3 | close, but untested: other firmware file and PCI IDs |
| Meteor Lake, Arrow Lake, Lunar Lake (e.g. `7F50`) | ACE, IPC4 only | **not supported** |

Meteor Lake and newer use a different DSP generation (ACE) and only the newer IPC4 protocol. The boot sequence, power handling and IPC3 replay in this fork do not carry over; supporting them would mean a new driver, and there is no such machine to test on. If you have one and want to help anyway, [issue #2](https://github.com/new-green/VoodooHDA-SOF/issues/2) lists the Linux data that would be needed.

## Helping with another laptop

A new laptop is a profile in `sof/profiles.json`, not new driver code. **[ADDING-HARDWARE.md](ADDING-HARDWARE.md)** has the whole path. In short:

- **Alder Lake-P (`51C8`), not the tested HP:** try the `candidate` profile with `-voodoosofcandidate`, check `SofMatch`, then send your data so your laptop gets its own profile.
- **Other cAVS (Tiger/Alder/Raptor Lake):** on Linux, with the internal mic working, collect the data with `sof/linux-capture/sof-trace.sh` and `nhlt_parse.py`, then open a "Support for another laptop" issue. Your laptop gets a `candidate` profile that you test with `-voodoosofcandidate`; after a clean test it becomes `reference-tested`.
- **ACE (Meteor Lake and newer):** not supported. The kernel log with `snd_sof.sof_debug=0xA00`, `lspci -nnvv` of the audio controller and the NHLT table are still welcome in [issue #2](https://github.com/new-green/VoodooHDA-SOF/issues/2).

The data contains your kernel log, ACPI tables and a short microphone recording, so look through it before you post it.

## Contributing

Issues and pull requests are welcome. Pick the matching template when you open an issue:

- **Bug report** (`bug`): the mic does not work or misbehaves. Check first that the kext is in `/Library/Extensions` and `-voodoosof` is set, and paste the output of `kextstat | grep VoodooHDA` and the log command from [Checking that it works](#checking-that-it-works).
- **Support for another laptop** (`new hardware`): you can capture data on Linux; see [Helping with another laptop](#helping-with-another-laptop).
- **Feature request** (`enhancement`, title `[Feature]: …`): a new feature or an improvement.
- A blank issue for a question.

[CONTRIBUTING.md](CONTRIBUTING.md) has the full checklist, the commands to paste, and how to build and test changes.

## Build

```sh
./build-kext.sh                 # -> build/VoodooHDA.kext (device names in English)
SOF_LANG=tr ./build-kext.sh     # Turkish device names ("Dahili Mikrofon")
tools/SofMicBar/build.sh        # -> tools/SofMicBar/build/SofMicBar.app
```

The firmware, the IPC replay data and the profile catalog are in `sof/`. The build checks them against `sof/SHA256SUMS` and `sof/profile_tool.py` (see [sof/README.md](sof/README.md)).

## Install

**Before you start**, keep a copy of your current `VoodooHDA.kext` and EFI.

> **Install it in `/Library/Extensions`, not through OpenCore.** VoodooHDA depends on IOAudioFamily, which on macOS 11 and later is in the system kernel collection. OpenCore injects kexts into the boot kernel collection, where IOAudioFamily is not available. The injection then fails with `OC: Prelinked injection VoodooHDA.kext (VoodooHDA.kext) - Invalid Parameter` and the kext never loads. This is true for stock VoodooHDA as well. If `VoodooHDA.kext` is in `EFI/OC/Kexts` or in `Kernel → Add` of your `config.plist`, remove it from both.

1. SIP has to allow kexts that are not signed by Apple: `csr-active-config` needs at least bit 0 (`CSR_ALLOW_UNTRUSTED_KEXTS`, 0x1). The test machine uses `03080000`.
2. Install the kext: with a release zip, unzip it and run `sudo bash install-kext.sh` in that folder (the script is next to the kext). From a build, `sudo bash install/install-kext.sh` (uses `build/VoodooHDA.kext`), or pass any kext path. The script backs the old kext up to `~/VoodooHDA-backup/` and checks the copy, swaps the kexts with two renames and rebuilds the auxiliary kext collection. If that fails or you interrupt it, it puts the old kext back and checks it. After a crash or power loss in the middle, `sudo bash install-kext.sh --recover` does that. If macOS asks for approval (exit code 2), allow it in System Settings → Privacy & Security and run `sudo bash install-kext.sh --finish`; until then the previous kext is kept, and `--recover` goes back to it. `--dry-run` checks everything without changing anything; `--help` lists the exit codes. If macOS says that system software was blocked, allow it in System Settings → Privacy & Security.
3. Add **`-voodoosof`** to `boot-args` (`NVRAM → Add → 7C436110-AB2A-4BBB-A880-FE41995C9F82 → boot-args`) and reboot.
4. Optional: for the menu bar app, unzip `SofMicBar.zip` and run `sudo bash install-sofmicbar.sh` in that folder (or `sudo bash install/install-sofmicbar.sh` after `tools/SofMicBar/build.sh`), then turn on "Start at login" in its menu. The app follows the system language (Turkish or English). To force one, run `defaults write local.voodoohda.sofmicbar language tr` (or `en`) and restart the app.

To roll back, remove `-voodoosof`. VoodooHDA then behaves like stock again.

### Boot arguments

| boot-arg | Effect |
|---|---|
| `-voodoosof` | enable the SOF/DMIC support (required) |
| `-voodoosofcandidate` | also use a `candidate` profile (not yet tested on that machine) |
| `voodoosofnr=0\|1\|2` | noise-reduced second device: off / on, 50 % (default) / on, 100 % |
| `voodoosofpm=0` | keep the DSP fully on while idle (no D0i3) |
| `-voodoosofdbg` | verbose logging (register dumps, every IPC) |
| `voodoosofstep=1..4` | debugging only: stop after probe / ROM init / firmware boot / IPC |

### Checking that it works

```sh
kextstat | grep VoodooHDA
/usr/bin/log show --last boot --predicate 'eventMessage CONTAINS "VoodooHDA SOF"' --style compact
```

A normal boot logs about ten lines: `enabled`, `FW_READY: version 2.2.0 …`, `firmware boot complete`, `ready`, `capture engine published`, and `DSP idle: D0i3` a few seconds later.

`tools/sof-test/` (build with `tools/sof-test/build.sh`) contains small command-line tools:

- `rec` records from a device and prints its level.
- `sofctl` reads or sets mute and NR strength. `sofctl status` prints the driver's health counters (state, IPC timeouts, D0i3 entries and exits, recoveries, watchdog restarts, last error); `ioreg -l -w0 | grep SofHealth` shows the same.
- `stress.sh` opens and closes both microphones many times, at once and overlapping, changes mute and NR strength while recording, and lets the DSP sleep and wake. It then checks the kernel log for errors. It needs a few minutes and records nothing to disk.

If the capture position freezes while recording, or the DSP stops answering, the driver restarts the microphone stream by itself (first only the stream, then the whole DSP if needed; at most 5 times per boot, 10 s apart). `sofctl test stall` and `sofctl test ipc` simulate both cases, but only when booted with `-voodoosofdbg`.

## How it works (short)

1. When VoodooHDA starts, `VoodooHDASof` maps the DSP BAR. It then follows Linux's `hda_dsp_cl_boot_firmware_iccmax()`: power up core 0, run ROM init, stream the signed firmware through the HDA code-loader DMA, and wait for `FW_READY` (IPC3).
2. It replays the IPC3 messages that Linux sends for `sof-hda-generic-2ch.tplg`: pipeline, volume component, and DMIC DAI config.
3. `VoodooHDASofEngine`, an `IOAudioEngine`, takes its samples directly from the DMIC host DMA ring. Positions are polled; no interrupts are used, so VoodooHDA's interrupt path is untouched. The noise-reduced engine runs RNNoise in `convertInputSamples`.
4. When idle, it writes D0I3C plus a compact `PM_GATE` IPC, the same sequence as `hda_dsp_set_D0_state()`.
5. A watchdog runs on the driver's own work loop, never on the audio work loop. When an engine sees the capture position frozen, or an IPC times out while someone records, the watchdog restarts the DMIC stream (`TRIG_STOP`/`PCM_FREE` and `PCM_PARAMS`/`TRIG_START` again). If IPC is broken, it powers the DSP down and boots it again first. Every restart starts a new "capture generation": the engines re-anchor their time stamps on it, and the noise reduction starts fresh.

The register layout and sequences are ported from the Linux SOF driver (`sound/soc/sof/intel/`). Source comments name the Linux function each part comes from.

## Licences and credits

- **VoodooHDA**: BSD 2-Clause, see [LICENSE](LICENSE) and [README-VoodooHDA.md](README-VoodooHDA.md). © CloverHackyColor, Slice and the VoodooHDA authors.
- **SOF support** (`tranc/VoodooHDASof*`): BSD 3-Clause. Ported from the Linux SOF Intel driver, whose SOF parts are dual-licensed GPL-2.0-only OR BSD-3-Clause, © Intel Corporation. The BSD-3-Clause option is used.
- **SOF firmware** (`sof/firmware/sof-adl.ri`): unmodified binary from [thesofproject/sof-bin](https://github.com/thesofproject/sof-bin), © Intel Corporation and others. See [sof/firmware/LICENCE.Intel](sof/firmware/LICENCE.Intel).
- **RNNoise** v0.1.1 (`tranc/rnnoise/`): BSD 3-Clause, © Xiph.Org Foundation, Mozilla, Jean-Marc Valin. See [tranc/rnnoise/COPYING](tranc/rnnoise/COPYING). It was adapted to run in the kernel, see [README.voodoo](tranc/rnnoise/README.voodoo).

There is NO WARRANTY, as the licences above say. Intel, HP and Apple are trademarks of their owners. This project is not affiliated with any of them.

