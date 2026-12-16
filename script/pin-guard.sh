#!/usr/bin/env bash
# The core submodule (limitorder-org/v1-core) is the commit this branch was written against, and its tree is that
# commit's tree.
# A dirty core checkout is not that commit. Reads only; writes nothing.
set -euo pipefail
cd "$(dirname "$0")/.."

CORE=8ae05c49106d985bf4a4e465f3343879fd29325d
TREE=09735c6bb30f7cf1ee0a8363510c75536e9aa11a
FORGE_STD=f3dae6e6ee381f25eb6a246f7da9b85c91a68219

got=$(git -C lib/v1-core rev-parse HEAD)
tree=$(git -C lib/v1-core rev-parse 'HEAD^{tree}')
if [[ "$got" != "$CORE" || "$tree" != "$TREE" ]]; then
  echo "pin-guard: core is $got tree $tree, want $CORE tree $TREE" >&2
  exit 1
fi
dirty=$(git -C lib/v1-core status --porcelain)
if [[ -n "$dirty" ]]; then
  echo "pin-guard: core checkout is dirty" >&2
  echo "$dirty" >&2
  exit 1
fi

std=$(git -C lib/forge-std rev-parse HEAD)
core_std=$(git -C lib/v1-core/lib/forge-std rev-parse HEAD)
if [[ "$std" != "$FORGE_STD" || "$core_std" != "$FORGE_STD" ]]; then
  echo "pin-guard: forge-std periphery $std core $core_std, want $FORGE_STD" >&2
  exit 1
fi

echo "pin-guard: core $CORE tree $TREE forge-std $FORGE_STD"
