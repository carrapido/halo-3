#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$here/pack_test_flags.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"${CXX:-clang++}" "${game_flags[@]}" -fno-threadsafe-statics -fobjc-arc "$here/pack_textures_test.cpp" \
  "$port"/sdk/d3d/metal_*.mm "$port/sdk/d3d/gpu_backend.cpp" "$port/sdk/d3d/xenos_vertex.cpp" \
  "$port/data/geometry_swap.cpp" "$port/shaders/shader_pack.cpp" "$here/pack_inflate.cpp" -framework Foundation \
  -framework Metal -framework QuartzCore -framework AppKit -lz -Wl,-dead_strip -Wl,-undefined,dynamic_lookup \
  -o "$work/pack_textures_test"
export HALO3_METAL_CACHE_DIR="$work/caches" HALO3_DATA="$work/data" HALO3_METAL_ASYNC_PIPELINES=0
export HALO3_METAL_BINARY_ARCHIVE=0 HALO3_METAL_WARM_CACHE=0 MTL_DEBUG_LAYER=1
"$work/pack_textures_test" "$work" 2>&1 | tee "$work/log.txt"
if grep -q "aborted due to an error\|failed assertion" "$work/log.txt"; then exit 1; fi
