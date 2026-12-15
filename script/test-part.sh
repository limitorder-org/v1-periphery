#!/usr/bin/env bash
# `forge test` in parts, for CI's parallel jobs. A part runs only its own test contracts, and forge test compiles only
# the test files a run's filters select, so a part compiles only what it runs. Every part but the last names its
# suites; the last is every suite the others do not name, so the parts together run every test `forge test` runs.
# CI runs each part in both id modes (OLO_HIGH_IDS unset and true): a part whose time goes to its tests has a job for
# each mode, one whose time goes to compiling runs both modes in one job, one after the other (--matrix).
#
#   script/test-part.sh                the parts: number, id modes and their jobs, suites
#   script/test-part.sh --matrix       CI's test jobs, as the workflow's matrix (JSON): part, name, ids
#   script/test-part.sh K [options]    part K: forge test with the part's filters and the options given
#
# Run script/build.sh first, as for forge test. OLO_HIGH_IDS passes through: OLO_HIGH_IDS=true script/test-part.sh 1.
set -euo pipefail
cd "$(dirname "$0")/.."

# Each part: its name; "split" (a job for each id mode) or "joint" (both modes in one job); the test contracts it runs,
# an alternation of whole names (none for the last). Measured on one thread: a replay suite at 3, 4 or 5 significant
# figures takes about 110 s (its two fuzz tests, 512 runs each, 70 and 40 s), the one at 6 about 45 s (200 runs), each
# uncross invariant suite about 25 s, every other suite less than 10 s; compiling a part takes 40-50 s (parts 1-4: the
# replay file and the part's own) or about 120 s (parts 5 and 6).
PARTS=(
  "replay at 5 figures;split;OloReplayFull5Test"
  "replay at 4 figures;split;OloReplayFull4Test"
  "replay at 3 figures;split;OloReplayFull3Test"
  "replay at 6 figures, uncross invariants;split;OloReplayFullTest|OloFlashUncrossInvariantTest|OloFlashUncrossAccountingInvariantTest"
  "deploy script and devnet;joint;OloDevnetTest|DeployOloTest"
  "the rest;joint;"
)
N=${#PARTS[@]}

name_of() { cut -d';' -f1 <<< "${PARTS[$1 - 1]}"; }
mode_of() { cut -d';' -f2 <<< "${PARTS[$1 - 1]}"; }
suites_of() { cut -d';' -f3 <<< "${PARTS[$1 - 1]}"; }

# every contract a part names exists: a renamed one would leave its part empty (its tests run in the last part instead)
named=()
for ((k = 1; k < N; ++k)); do
  IFS='|' read -r -a names <<< "$(suites_of "$k")"
  for c in "${names[@]}"; do
    if ! grep -rqE "^contract ${c}( |$)" test; then
      echo "test-part.sh: part $k names ${c}, which test/ does not declare" >&2
      exit 1
    fi
    named+=("$c")
  done
done

if [[ $# -eq 0 ]]; then
  for ((k = 1; k <= N; ++k)); do
    if [[ $(mode_of "$k") == split ]]; then jobs="a job for each id mode"; else jobs="both id modes in one job"; fi
    printf '%s  %s (%s): %s\n' "$k" "$(name_of "$k")" "$jobs" "$(suites_of "$k" | sed 's/|/, /g; s/^$/every suite not named above/')"
  done
  exit 0
fi

if [[ $1 == --matrix ]]; then
  entries=()
  for ((k = 1; k <= N; ++k)); do
    if [[ $(mode_of "$k") == split ]]; then modes=(default high); else modes=("default high"); fi
    for ids in "${modes[@]}"; do
      entries+=("{\"part\":$k,\"name\":\"$(name_of "$k")\",\"ids\":\"$ids\"}")
    done
  done
  (IFS=','; echo "[${entries[*]}]")
  exit 0
fi

if [[ ! $1 =~ ^[1-9][0-9]*$ ]] || (($1 > N)); then
  echo "usage: script/test-part.sh [--matrix | K [forge test options]] (K from 1 to $N; no argument lists the parts)" >&2
  exit 2
fi
K=$1
shift
if ((K < N)); then
  exec forge test --match-contract "^($(suites_of "$K"))\$" "$@"
fi
exec forge test --no-match-contract "^($(IFS='|'; echo "${named[*]}"))\$" "$@"
