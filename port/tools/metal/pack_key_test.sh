#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$here/pack_test_flags.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"${CXX:-clang++}" "${game_flags[@]}" -fno-threadsafe-statics -fobjc-arc "$here/pack_key_test.mm" \
  "$port/sdk/d3d/metal_resources.mm" "$port/sdk/d3d/metal_pack_pipeline.mm" "$port/sdk/d3d/gpu_backend.cpp" \
  -framework Foundation -framework Metal -lz -Wl,-dead_strip -Wl,-no_fixup_chains -Wl,-undefined,dynamic_lookup \
  -o "$work/pack_key_test"
TMPDIR="$work" "$work/pack_key_test"
