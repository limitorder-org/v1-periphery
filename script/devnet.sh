#!/usr/bin/env bash
# The OloBook devnet: starts anvil (or uses RPC_URL), puts Multicall3 at its canonical address, runs
# script/OloDevnet.s.sol (deploy, the book born with a global fee floor of 50 ppm; a scenario emitting every event of
# docs/OLO_INDEXING.md 4.2 through every call path of 4.3, versions of a market by share and by fee among them, and
# handing the book to an OloSentinel; the sentinel's ops a day later and the way back past their grace, moving anvil's
# clock between the phases (evm_increaseTime: the devnet's chain time ends about 8 days past the wall clock); Flip to
# Make: a Broker clone and its FlipStrategy, FTM orders and their flips by router swaps with FLIPS hops and by a direct
# call, some fills left pending a flip; optional random operations; then the reference indexer's check against the
# chain) and writes the devnet JSON (format: docs/DEPLOY_OLO.md, section 7). anvil keeps running afterwards unless
# --exit is given.
#
#   script/devnet.sh [--random N] [--seed S] [--high-ids] [--port P] [--out PATH] [--exit] [--forge]
#
#   --random N   N seeded random valid operations by several actors after the scenario (default 0)
#   --seed S     their seed (default 1): on a fresh anvil the same N and S give the same transactions and state
#   --high-ids   token ids at the registry's top: before the first listing the book's (and the extension's) token
#                count is stored as 2^32 - 6 (anvil_setStorageAt, slot 3), so the five tokens take ids 2^32 - 5 ..
#                2^32 - 1 (the core's 32-bit ids; every C, account key and DEPOSIT/WITHDRAW op uses all 32 bits)
#   --port P     anvil's port (default 8545); ignored with RPC_URL
#   --out PATH   where the JSON goes (default deployments/devnet.json; also DEVNET_OUT); written once, at the end
#   --exit       stop the anvil this script started when done
#   --forge      send with `forge script --broadcast --slow` (any node; ~0.3 s a transaction) instead of the fast
#                impersonating sender (script/olo/send.mjs, anvil and Node 18+)
#
# Env: RPC_URL (use this node instead of starting anvil), ROUTER_ARTIFACT (the router's .json artifact, a shipping
# build's, as the deploy script takes it; constructor (book, weth); default out-hirun/OloRouter.sol/OloRouter.json,
# `none` for no router), MNEMONIC (default anvil's), FOUNDRY_OUT / FOUNDRY_CACHE_PATH (the scripts' build dirs, default
# out-scripts / cache-scripts). The book and its extension come from the core's shipping build
# (lib/v1-core/out-hirun/), the sentinel from the core's sentinel build (lib/v1-core/out-sentinel/),
# the default router from this repo's (out-hirun/): script/build.sh runs here when one of them is missing. RPC_URL
# must take anvil's evm_increaseTime and evm_mine. The Broker's and FlipStrategy's factories come from this repo's
# broker build (out-broker/), built by script/build.sh too. Runs on different ports do not share files: each has its own work
# file, logs and broadcast dir.
set -euo pipefail

PORT=8545
RANDOM_N=0
SEED=1
HIGH_IDS=0
EXIT=0
SENDER=fast
OUT=${DEVNET_OUT:-}
while [[ $# -gt 0 ]]; do
  case "$1" in
    --random) RANDOM_N="$2"; shift 2 ;;
    --seed) SEED="$2"; shift 2 ;;
    --high-ids) HIGH_IDS=1; shift ;;
    --port) PORT="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --exit) EXIT=1; shift ;;
    --forge) SENDER=forge; shift ;;
    -h | --help) awk 'NR > 1 && !/^#/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    *) echo "devnet.sh: unknown option $1 (see --help)" >&2; exit 2 ;;
  esac
done
# --out is relative to where the script was called from
if [[ -n $OUT && $OUT != /* ]]; then OUT="$PWD/$OUT"; fi

cd "$(dirname "$0")/.."
OUT=${OUT:-$PWD/deployments/devnet.json}

for tool in forge cast anvil; do
  command -v "$tool" > /dev/null || { echo "devnet.sh: $tool not found (install Foundry)" >&2; exit 1; }
done
if [[ $SENDER == fast ]] && ! command -v node > /dev/null; then
  echo "devnet.sh: node not found; sending with forge (slow)" >&2
  SENDER=forge
fi

export FOUNDRY_OUT="${FOUNDRY_OUT:-out-scripts}"
export FOUNDRY_CACHE_PATH="${FOUNDRY_CACHE_PATH:-cache-scripts}"
RUN_ID="$PORT-$$"
LOG_DIR="${FOUNDRY_CACHE_PATH}/devnet/$RUN_ID"
# the phases' JSON while they run: under deployments/ (fs_permissions), one per run, moved to OUT at the end
WORK="deployments/devnet-$RUN_ID.local.json"
mkdir -p "$LOG_DIR" deployments
export FOUNDRY_BROADCAST="$LOG_DIR/broadcast"
export DEVNET_JSON="$WORK"
T0=$(date +%s)

# one build at a time into the shared build dirs (concurrent devnets on other ports)
locked() {
  if command -v flock > /dev/null; then
    flock "${FOUNDRY_CACHE_PATH}/.devnet-build.lock" "$@"
  else
    "$@"
  fi
}
# the router: ROUTER_ARTIFACT, else the shipping build's; ROUTER_ARTIFACT=none for no router
ROUTER_DEFAULT=out-hirun/OloRouter.sol/OloRouter.json
ROUTER_ARTIFACT=${ROUTER_ARTIFACT:-$ROUTER_DEFAULT}
if [[ $ROUTER_ARTIFACT == none ]]; then ROUTER_ARTIFACT=; fi
export ROUTER_ARTIFACT
CORE_OUT=lib/v1-core/out-hirun
SENTINEL_ARTIFACT=lib/v1-core/out-sentinel/OloSentinel.sol/OloSentinel.json
BROKER_ARTIFACTS=(out-broker/BrokerFactory.sol/BrokerFactory.json out-broker/FlipStrategyFactory.sol/FlipStrategyFactory.json)
if [[ ! -f $CORE_OUT/OloBook.sol/OloBook.json || ! -f $CORE_OUT/OloBookExt.sol/OloBookExt.json ||
  ! -f $SENTINEL_ARTIFACT || ($ROUTER_ARTIFACT == "$ROUTER_DEFAULT" && ! -f $ROUTER_DEFAULT) ||
  ! -f ${BROKER_ARTIFACTS[0]} || ! -f ${BROKER_ARTIFACTS[1]} ]]; then
  echo "building the shipping artifacts ($CORE_OUT/, lib/v1-core/out-sentinel/, out-hirun/, out-broker/)"
  locked script/build.sh > "$LOG_DIR/hirun.log" 2>&1 || { cat "$LOG_DIR/hirun.log"; exit 1; }
fi
locked forge build script/OloDevnet.s.sol script/olo/Multicall3.sol > "$LOG_DIR/build.log" 2>&1 ||
  { cat "$LOG_DIR/build.log"; exit 1; }

ANVIL_PID=
cleanup() {
  rm -f "$WORK"
  if [[ -n $ANVIL_PID && ($EXIT == 1 || ${1:-0} != 0) ]]; then kill "$ANVIL_PID" 2> /dev/null || true; fi
}
trap 'code=$?; cleanup $code; exit $code' EXIT
if [[ -z ${RPC_URL:-} ]]; then
  RPC_URL="http://127.0.0.1:$PORT"
  if cast chain-id --rpc-url "$RPC_URL" > /dev/null 2>&1; then
    echo "devnet.sh: something already listens on port $PORT (set RPC_URL to use it, or pick --port)" >&2
    exit 1
  fi
  mnemonic=()
  [[ -n ${MNEMONIC:-} ]] && mnemonic=(--mnemonic "$MNEMONIC")
  anvil --port "$PORT" --chain-id 31337 --balance 1000000 ${mnemonic[@]+"${mnemonic[@]}"} --silent > "$LOG_DIR/anvil.log" 2>&1 &
  ANVIL_PID=$!
  for _ in $(seq 100); do
    cast chain-id --rpc-url "$RPC_URL" > /dev/null 2>&1 && break
    sleep 0.1
  done
fi
export RPC_URL
CHAIN=$(cast chain-id --rpc-url "$RPC_URL")

MC3=0xcA11bde05977b3631167028862bE2a173976CA11
if [[ $(cast code "$MC3" --rpc-url "$RPC_URL") == 0x ]]; then
  CODE=$(sed -n 's/.*"deployedBytecode":{"object":"\(0x[0-9a-f]*\)".*/\1/p' "$FOUNDRY_OUT/Multicall3.sol/Multicall3.json")
  cast rpc anvil_setCode "$MC3" "$CODE" --rpc-url "$RPC_URL" > /dev/null
fi

# phase <signature> [args...]: simulates the phase, then sends its transactions
phase() {
  local sig=$1
  shift
  local name=${sig%%(*}
  local log="$LOG_DIR/$name.log"
  local send=()
  [[ $SENDER == forge && $name != finish ]] && send=(--broadcast --slow)
  local dry="$FOUNDRY_BROADCAST/OloDevnet.s.sol/$CHAIN/dry-run/$name-latest.json"
  rm -f "$dry"
  if ! forge script script/OloDevnet.s.sol:OloDevnet --sig "$sig" "$@" --rpc-url "$RPC_URL" --isolate -g 150 \
    --gas-limit 100000000000 ${send[@]+"${send[@]}"} > "$log" 2>&1; then
    cat "$log" >&2
    echo "devnet.sh: phase $name failed (log: $log)" >&2
    exit 1
  fi
  sed -n '/^== Logs ==/,/^$/p' "$log" | sed '1d;/^$/d'
  if [[ $SENDER == fast && -f $dry ]] && grep -q '"transactionType"' "$dry"; then
    node script/olo/send.mjs "$dry" "$RPC_URL"
  fi
}

# advance <seconds>: anvil's clock moved on and a block mined at the new time, which the next phase starts from
advance() {
  cast rpc evm_increaseTime "$1" --rpc-url "$RPC_URL" > /dev/null
  cast rpc evm_mine --rpc-url "$RPC_URL" > /dev/null
}

echo "devnet on $RPC_URL (chain $CHAIN)${ROUTER_ARTIFACT:+, router from $ROUTER_ARTIFACT}"
phase "deploy()"
if [[ $HIGH_IDS == 1 ]]; then
  # the book's and the extension's tokenCount (storage slot 3): 2^32 - 6, so the five tokens take the last five ids
  COUNT=0x$(printf '%064x' $(((1 << 32) - 6)))
  for member in book ext; do
    ADDR=$(sed -n "s/.*\"$member\": \"\(0x[0-9a-fA-F]*\)\".*/\1/p" "$WORK")
    cast rpc anvil_setStorageAt "$ADDR" 0x3 "$COUNT" --rpc-url "$RPC_URL" > /dev/null
  done
  echo "high ids: token count stored as 2^32 - 6"
fi
phase "scenario()"
# the sentinel's first ops run a day after they were scheduled (its delay); the way back past their grace (7 days)
advance $((86400 + 60))
phase "sentinelRun()"
advance $((7 * 86400 + 3600))
phase "sentinelEnd()"
phase "ftm()"
if [[ $RANDOM_N != 0 ]]; then phase "random(uint256,uint256)" "$RANDOM_N" "$SEED"; fi
END=$(cast block-number --rpc-url "$RPC_URL")
phase "finish(uint256,uint256,uint256)" "$END" "$RANDOM_N" "$SEED"

mkdir -p "$(dirname "$OUT")"
mv -f "$WORK" "$OUT"
echo "wrote $OUT (blocks to $END) in $(($(date +%s) - T0)) s"
if [[ -n $ANVIL_PID ]]; then
  if [[ $EXIT == 1 ]]; then
    echo "anvil stopped (--exit)"
  else
    echo "anvil keeps running on $RPC_URL (pid $ANVIL_PID): kill $ANVIL_PID to stop it"
    trap 'rm -f "$WORK"' EXIT
  fi
fi
