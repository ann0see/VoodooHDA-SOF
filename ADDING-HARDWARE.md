# Adding another laptop

**English** | [Türkçe](ADDING-HARDWARE.tr.md)

A new laptop is not new driver code. It is a **profile** in [`sof/profiles.json`](sof/profiles.json): which machine it is (PCI ID, subsystem, optionally revision), and which firmware, topology and capture format it uses. A profile starts as `candidate` and becomes `reference-tested` only after it was tested on that laptop. How matching works: [ARCHITECTURE.md](ARCHITECTURE.md).

Part A is for laptop owners, part B for whoever writes the profile (often the maintainer).

## Part A: you have the laptop

### 1. Check the generation

Find your audio controller's PCI ID: on macOS `ioreg -rxc IOPCIDevice -d1 | grep -E '^\+-o|"class-code"|"device-id"' | grep -B1 -A1 '<00030400>'` (`<c8510000>` means `51C8`), on Linux `lspci -nn | grep -i audio`.

| Generation | Example PCI IDs | What you can do |
|---|---|---|
| Alder Lake-P (12th gen) | `51C8` | step 2: try the existing candidate profile on macOS |
| other cAVS: Tiger Lake, Raptor Lake, other Alder Lake | `A0C8`, `51CA`, `7A50`, … | step 3: send Linux data; a new platform may need code (part B, case 4) |
| ACE: Meteor, Arrow, Lunar Lake and newer | `7E28`, `7F50`, `A828` | not supported (IPC4 only). Data is still welcome in [issue #2](https://github.com/new-green/VoodooHDA-SOF/issues/2) |

### 2. Alder Lake-P (`51C8`): try the candidate profile

Laptops with `51C8` but another subsystem ID than the tested HP get the HP data as the `candidate` profile `adl-p-generic-2ch`. Install the kext as in the README, add **`-voodoosofcandidate`** next to `-voodoosof` in boot-args, reboot, then:

```sh
ioreg -l -w0 | grep -o '"SofMatch" = {[^}]*}'
ioreg -l -w0 | grep -o '"SofHealth" = {[^}]*}'
/usr/bin/log show --last boot --predicate 'eventMessage CONTAINS "VoodooHDA SOF"' --style compact | grep -iE 'profile|error|FAILED|disabled'
```

`MatchState` should say `matched` and `Profile` `adl-p-generic-2ch`. Record a few seconds in QuickTime with "Internal Microphone". Whether it works or not, go on with step 3: your laptop gets its own profile only from your data. A kext bug can panic the machine, so keep a working kext to go back to.

### 3. Collect the data on Linux

Use a recent distribution and make sure the internal mic works there with SOF (`arecord -l` lists a DMIC device). Then:

```sh
sudo bash sof/linux-capture/sof-trace.sh setup      # turns on SOF IPC logging
# reboot
sudo bash sof/linux-capture/sof-trace.sh collect    # add --pci 0000:00:1f.3 --dmic hw:X,Y if yours differ
```

Use the output folder (`~/sof-ref/trace-*`) only if its `MANIFEST.txt` says `COMPLETE`. `sudo bash sof/linux-capture/sof-trace.sh cleanup` turns the logging off again. On a live stick, add `snd_sof.sof_debug=0xA00` to the kernel command line instead of `setup` (a live stick forgets `/etc`).

Also run:

```sh
lspci -nnv -s 00:1f.3 | head -3                    # PCI ID and subsystem
cat /sys/bus/pci/devices/0000:00:1f.3/revision
sudo dmesg | grep -iE 'Firmware file|Firmware info|Firmware: ABI|Topology file'
python3 -I sof/linux-capture/nhlt_parse.py ~/sof-ref/trace-*/firmware/NHLT.aml   # ends with the DMIC signature
```

### 4. Open an issue

Use the **Support for another laptop** template and paste or attach everything from step 3, and the result of step 2 if you tried it. The folder contains your kernel log, ACPI tables and a short mic recording: look through it first. Do not post serial numbers or other personal identifiers.

### 5. Test the candidate build

You get a kext built with your profile (`candidate`). Boot it with `-voodoosof -voodoosofcandidate` and send:

- the three commands from step 2,
- the result of `./stress.sh` from `sof-test-tools.zip` in the release (or `tools/sof-test/build.sh` from the repo; after unzipping run `xattr -cr .` in that folder once). It says `OK: no problem found` only when every check could run,
- what you tested: recording, the noise-reduction device, mute and input level, both devices at once, a longer recording, idle (D0i3), and whether sleep/wake works (not supported yet).

With that, the profile can become `reference-tested` and you no longer need `-voodoosofcandidate`.

## Part B: writing the profile

Work in `sof/`. Every file there must be listed in `SHA256SUMS`, and the build only uses what `profile_tool.py check` accepts.

### 1. Extract and compare

```sh
python3 -I linux-capture/sof_ipc_extract.py ~/sof-ref/trace-*/dmesg-trace.txt replay-<id>.json
python3 -I linux-capture/nhlt_parse.py ~/sof-ref/trace-*/firmware/NHLT.aml --signature
python3 -I profile_tool.py compare profiles.json ../tranc/VoodooHDASof.h replay-<id>.json --nhlt-signature <signature>
```

`compare` never says "supported". It says one of these:

- `MATCHES_TOPOLOGY <id>`: the IPC messages are the same as an existing topology,
- `same shape, N message(s) differ`: same operations, different DMIC/PCM configuration,
- `message types differ`: another pipeline.

### 2. Add what is needed

| Case | What to add | Driver code |
|---|---|---|
| 1. same topology (and, ideally, same NHLT signature) | a profile pointing to the existing `firmware` and `topology`, with a match rule `{ "pci": "8086:xxxx", "subsystem": "vvvv:dddd" }` | none |
| 2. same shape, different messages | the replay file + a `topologies` entry with its `ops` (`init`, `pcm_params`, `trigger_start`, `trigger_stop`, `pcm_free`, `teardown` as `[first, last]`) and `controls` (`switch`, `volume`: the capture switch/volume SET_VALUE in `init`), then the profile | none |
| 3. different message types | a topology entry if `profile_tool.py check` accepts its operations; if not, the driver needs work | maybe |
| 4. another cAVS PCI ID or generation | a `platforms` entry (or the ID added to an existing one) **only after** the registers, boot and power sequence were checked against Linux for that part; a `firmware` entry if it uses another blob (`version` and `abi` must match the blob) | review, maybe code |
| 5. another capture format (4 mics, 24 bit, …) | not yet: DMA, CoreAudio and RNNoise are built for 48 kHz / 2 ch / 16 bit | yes (plan PR-12) |
| 6. ACE / IPC4 | an `unsupported` entry with the reason | a new backend (PR-13) |

Every new profile starts as:

```json
{
  "id": "vendor-model",
  "label": "Vendor Model",
  "platform": "cavs-adl-ipc3",
  "firmware": "sof-adl-v2.2",
  "topology": "sof-hda-generic-2ch",
  "match": [{ "pci": "8086:51c8", "subsystem": "vvvv:dddd" }],
  "capture": { "rate_hz": 48000, "channels": 2, "bits": 16, "ring_bytes": 65536, "period_bytes": 4096 },
  "nhlt": { "normalizer": 1, "signature": "<from nhlt_parse.py --signature>" },
  "quirks": [],
  "status": "candidate"
}
```

The most specific rule wins, so a subsystem rule takes the laptop away from the generic `51C8` candidate. Two equally specific rules that pick different profiles are refused at build time and, if one slipped through, at boot.

### 3. Check and build

```sh
shasum -a 256 firmware/sof-adl.ri firmware/LICENCE.Intel ipc-replay.json profiles.json [new files] > SHA256SUMS
python3 -I profile_tool.py check profiles.json ../tranc/VoodooHDASof.h
cd .. && for t in tests/test-*.sh; do bash "$t" | tail -1; done     # the golden reference profile must not change
SOF_PROFILES=<id> ./build-kext.sh          # a kext with only that profile, for the tester
```

`build/VoodooHDA.kext.build-info` and the kext's `VoodooSofCatalog` Info.plist key show what went in.

### 4. After the test

When the owner's results (part A, step 5) are clean, set `"status": "reference-tested"` and add the `tested` record (`macos`, and `yes`/`no`/`partial`/`experimental`/`untested` for each feature). Then regenerate the README table with `python3 -I profile_tool.py matrix profiles.json ../tranc/VoodooHDASof.h`, add a CHANGELOG line, and open the pull request with the template. Keep CI/mock results and hardware results apart.
