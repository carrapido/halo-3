#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$here/pack_test_flags.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"${CXX:-clang++}" "${game_flags[@]}" ${READBACK_TEST_FLAGS:-} -fno-threadsafe-statics -fobjc-arc \
  "$here/readback_test.mm" "$port"/sdk/d3d/metal_*.mm "$port/sdk/d3d/gpu_backend.cpp" "$port/sdk/d3d/xenos_vertex.cpp" \
  "$port/data/geometry_swap.cpp" "$port/shaders/shader_pack.cpp" "$here/pack_inflate.cpp" -framework Foundation \
  -framework Metal -framework QuartzCore -framework AppKit -lz -Wl,-dead_strip -Wl,-no_fixup_chains \
  -Wl,-undefined,dynamic_lookup -o "$work/readback_test"
export HALO3_METAL_CACHE_DIR="$work/caches" HALO3_DATA="$work/data"
export HALO3_METAL_WARM_CACHE=0 HALO3_METAL_STATS=1 MTL_DEBUG_LAYER=1
for snapshots in 1 0; do
  HALO3_METAL_READBACK_SNAPSHOT=$snapshots "$work/readback_test" 2>&1 | tee "$work/snapshots-$snapshots.txt"
  if grep -q "aborted due to an error\|failed assertion" "$work/snapshots-$snapshots.txt"; then exit 1; fi
done
