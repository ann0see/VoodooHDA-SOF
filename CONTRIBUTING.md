# Contributing

**English** | [Türkçe](CONTRIBUTING.tr.md)

Thanks for wanting to help! This is a hobby project, developed and tested on one laptop (HP ProBook 440 G9), so replies can take a while. Every issue is read, though.

## Which issue template?

| You want to… | Template | Label |
|---|---|---|
| report that the mic does not work or misbehaves | **Bug report** | `bug` |
| get your laptop supported and can capture data on Linux | **Support for another laptop** | `new hardware` |
| ask for a new feature or an improvement | **Feature request**, title starts with `[Feature]:` | `enhancement` |
| ask a question | a blank issue | `question` |

Meteor Lake and newer (for example PCI `7F50`) use the ACE DSP with IPC4 only, and that is not supported. Before you ask, see [Which Intel generations](README.md#which-intel-generations) and [issue #2](https://github.com/new-green/VoodooHDA-SOF/issues/2).

## Before you open a bug report

1. **Check the install.** The kext has to be in `/Library/Extensions`. OpenCore cannot inject VoodooHDA on macOS 11+ (`OC: Prelinked injection VoodooHDA.kext - Invalid Parameter`). `-voodoosof` has to be in your boot-args.
2. Run these and paste the output into the issue:

   ```sh
   kextstat | grep VoodooHDA
   nvram boot-args
   /usr/bin/log show --last boot --predicate 'eventMessage CONTAINS "VoodooHDA SOF"' --style compact
   ioreg -rxc IOPCIDevice -d1 | grep -E '^\+-o|"class-code"|"device-id"' | grep -B1 -A1 '<00030400>'
   ```

   If `kextstat` prints nothing, the kext never loaded; go back to step 1. The last command shows your audio controller (`<c8510000>` means `0x51C8`). In zsh, type `/usr/bin/log`: plain `log` is a shell builtin and prints nothing.
3. If the log does not make the problem clear, boot once with `-voodoosofdbg` added to boot-args and paste that log instead.
4. Say whether the internal mic works on Linux with SOF. That tells hardware problems apart from driver problems.

Copy the commands from this page as they are. Some editors and chat apps turn `'` and `"` into curly quotes, and then the commands fail.

## Data from another laptop

Follow **[ADDING-HARDWARE.md](ADDING-HARDWARE.md)**: part A for laptop owners (check the generation, try the candidate profile on `51C8`, collect the Linux data, open the issue, test the candidate build), part B for writing the profile (`sof_ipc_extract.py`, `profile_tool.py compare`, the profile entry, `profile_tool.py check`, `SOF_PROFILES=<id> ./build-kext.sh`, `reference-tested` after the test).

- **cAVS** (Tiger/Alder/Raptor Lake): use the capture only if its `MANIFEST.txt` says `COMPLETE`.
- **ACE** (Meteor Lake and newer): not supported; see issue #2 for what is still useful.

Captures contain your kernel log, ACPI tables and a short microphone recording. Look through them before you attach them, and leave out serial numbers and other personal identifiers.

## Code

Pull requests are welcome. Please keep them small and focused.

- **Build:** `./build-kext.sh` (add `SOF_LANG=tr` for Turkish device names). The Xcode Command Line Tools are enough. `tools/SofMicBar/build.sh` builds the menu bar app.
- **Tests:**

  ```sh
  /bin/bash tests/test-install-kext.sh build/VoodooHDA.kext
  /bin/bash tests/test-install-sofmicbar.sh tools/SofMicBar/build/SofMicBar.app
  tests/test-sof-trace.sh
  tests/test-replay-tool.sh
  tests/test-profile-tool.sh
  tests/test-sof-logic.sh
  tests/test-nhlt.sh
  ```

  They never touch the real system. CI runs them too, along with `bash -n` and ShellCheck on every script. Shell scripts must keep working with macOS `/bin/bash` 3.2.
- **Kernel code** (`tranc/`): test it on real hardware, and run `tools/sof-test/stress.sh` afterwards. Write in the pull request which laptop, macOS version and boot-args you used, and paste the boot log. A kext bug can panic the machine, so keep a working kext to fall back on.
- **Docs:** README, CHANGELOG and this file exist in English and Turkish. If you can't write one of them, say so in the pull request and it will be translated.
- **SOF data:** everything in `sof/` is checked against `sof/SHA256SUMS`. A new device is a profile in `sof/profiles.json` (status `candidate` until it was tested on the real machine), not new driver code; `python3 -I sof/profile_tool.py check sof/profiles.json tranc/VoodooHDASof.h` checks it, and `build-kext.sh` runs it on every build. `tests/test-profile-tool.sh` must keep passing, including the golden reference profile.

## Licence

By contributing you agree that your contribution is released under the licence of the files you change: BSD 2-Clause for VoodooHDA and BSD 3-Clause for the SOF support and RNNoise. See [Licences and credits](README.md#licences-and-credits).
