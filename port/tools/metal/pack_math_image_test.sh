#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$here/pack_test_flags.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"${CXX:-clang++}" "${game_flags[@]}" -fno-threadsafe-statics -fobjc-arc "$here/pack_math_image_test.mm" \
  "$port/sdk/d3d/metal_pack_pipeline.mm" "$port/sdk/d3d/metal_pack_bind.mm" "$port/sdk/d3d/xenos_vertex.cpp" \
  "$port/data/geometry_swap.cpp" "$port/shaders/shader_pack.cpp" "$here/pack_inflate.cpp" -framework Foundation \
  -framework Metal -lz -Wl,-dead_strip -Wl,-no_fixup_chains -Wl,-undefined,dynamic_lookup \
  -o "$work/pack_math_image_test"
export HALO3_DATA="$work/data" MTL_DEBUG_LAYER=1
if [ -z "${HALO3_MSL_ARCHIVE:-}" ]; then
  "$work/pack_math_image_test" test "$work" "$@"
else
  export HALO3_METAL_MSL_ARCHIVE="$HALO3_MSL_ARCHIVE"
  "$work/pack_math_image_test" measure \
    "${HALO3_SHADER_PACK:?HALO3_MSL_ARCHIVE needs HALO3_SHADER_PACK=<version 2 pack>}" "$@"
fi
