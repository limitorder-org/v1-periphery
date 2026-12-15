#!/usr/bin/env bash
# The shipping builds the tests, the deploy script and the devnet deploy from:
#   - the core's book and extension: lib/v1-core' own `FOUNDRY_PROFILE=hirun forge build src`, run in that
#     project (its foundry.toml, paths and remappings), so lib/v1-core/out-hirun/ holds the core's
#     bytecode byte for byte (a build of the core's sources from this project would not: other paths, other metadata);
#   - the core's sentinel (OloSentinel, the book's owner): its own `FOUNDRY_PROFILE=sentinel forge build sentinel`
#     there (120 runs), into lib/v1-core/out-sentinel/;
#   - the router: this repo's `FOUNDRY_PROFILE=hirun forge build src/router/OloRouter.sol` (20,000 runs) into out-hirun/.
#     The router is built on its own: via-IR's output depends on every file compiled with it, and OloFlashUncross is
#     not part of that compilation.
#   - OloFlashUncross: `FOUNDRY_PROFILE=hirun forge build src/uncross/OloFlashUncross.sol`, also into out-hirun/.
#   - Broker and FlipStrategy: `FOUNDRY_PROFILE=broker forge build src/broker src/hosting`
#     (120 runs), into out-broker/, isolated from the router and the test compilation.
# The core's submodules are checked out first when they are not (its forge-std is one of its remappings, which its
# bytecode's metadata records).
#
#   script/build.sh
set -euo pipefail
cd "$(dirname "$0")/.."

command -v forge > /dev/null || { echo "build.sh: forge not found (install Foundry)" >&2; exit 1; }
if [[ ! -f lib/v1-core/foundry.toml || ! -f lib/v1-core/lib/forge-std/src/Test.sol ]]; then
  git submodule update --init --recursive
fi
# the build dirs a caller set are for its own build, not these
unset FOUNDRY_OUT FOUNDRY_CACHE_PATH
(cd lib/v1-core && FOUNDRY_PROFILE=hirun forge build src)
(cd lib/v1-core && FOUNDRY_PROFILE=sentinel forge build sentinel)
FOUNDRY_PROFILE=hirun forge build src/router/OloRouter.sol
FOUNDRY_PROFILE=hirun forge build src/uncross/OloFlashUncross.sol

# Broker/Flip must not change the router's graph or use its 20,000-run profile.
FOUNDRY_PROFILE=broker forge build src/broker src/hosting
