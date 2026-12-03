#!/bin/bash
# Mock lifecycle tests (plan v2, 20.2) for tranc/VoodooHDASofLogic.h: the code the driver uses for
# topology init/teardown, capture start/stop and watchdog decisions, compiled for user space and run
# against a mock that fails at every step. The ownership table is the reference topology's, from
# sof/profile_tool.py. Needs a C++ compiler (c++/clang++/g++) and python3; runs on Linux and macOS.
# L05 (two engines on one stream), L06 (stop during recovery) and L09 (health publishing) depend on
# IOKit locking and are checked on real hardware (tools/sof-test/stress.sh), not here.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$HERE/.."
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
CXX="${CXX:-$(command -v c++ || command -v clang++ || command -v g++)}"
[ -n "$CXX" ] || { echo "no C++ compiler"; exit 1; }
read -r INIT_FIRST INIT_COUNT TD_FIRST TD_COUNT CREATOR < <(python3 -I - "$ROOT/sof/profiles.json" "$ROOT/tranc/VoodooHDASof.h" "$ROOT/sof/profile_tool.py" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location('pt', sys.argv[3]); pt = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pt)
cat = pt.load(sys.argv[1], sys.argv[2])
t = cat['topo'][cat['prof']['hp-probook-440-g9']['topology']]
(a, b), (c, d) = t['spans']['init'], t['spans']['teardown']
print(a, b - a + 1, c, d - c + 1, ','.join('0x%04x' % x for x in t['creator']))
PY
)
"$CXX" -std=c++11 -Wall -Wextra -Werror -O1 -DINIT_FIRST="$INIT_FIRST"U -DINIT_COUNT="$INIT_COUNT"U \
	-DTD_FIRST="$TD_FIRST"U -DTD_COUNT="$TD_COUNT"U -DREF_CREATOR="$CREATOR" \
	"$HERE/logic/test_sof_logic.cpp" -o "$T/logic"
"$T/logic"
