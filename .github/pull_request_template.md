<!-- Plan v2, 21.2. Keep pull requests small and about one thing. Kernel code needs a test on real hardware. -->

**Problem:**

**Scope and why:**

**Current behaviour:**

**New behaviour / data contract:**

**Shared data reused (firmware, topology, profile):**

**Files / classes changed:**

**Reference profile regression** (`tests/test-profile-tool.sh`, golden file unchanged?):

**New profile validator result** (`python3 -I sof/profile_tool.py check sof/profiles.json tranc/VoodooHDASof.h`):

**Tests, kept apart:**
- Mock / CI (`tests/*.sh`):
- Real hardware (laptop, macOS version, boot-args, boot log, `tools/sof-test/stress.sh` result):

**Firmware / topology / build size difference** (build-info `embedded data:` line):

**Known gaps:**

**How to revert:**
