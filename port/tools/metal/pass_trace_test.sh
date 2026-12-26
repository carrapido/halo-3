#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
port="$here/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
flags=(-std=c++17 -O1 -fno-exceptions -fno-rtti -fno-strict-aliasing -fno-threadsafe-statics -fwrapv
  -mmacosx-version-min=13.0 -DHALO3_64BIT=1 -include "$port/sdk/runtime/port_abi.h" -I"$port/../third_party" -w)
"${CXX:-clang++}" "${flags[@]}" -fobjc-arc "$here/pass_trace_test.mm" "$port"/sdk/d3d/metal_*.mm \
  "$port/sdk/d3d/gpu_backend.cpp" "$port/sdk/d3d/xenos_vertex.cpp" "$port/data/geometry_swap.cpp" \
  "$port/shaders/shader_pack.cpp" -framework Foundation -framework Metal -framework QuartzCore -framework AppKit \
  -lz -Wl,-dead_strip -Wl,-no_fixup_chains -Wl,-undefined,dynamic_lookup -o "$work/pass_trace_test"
export HALO3_METAL_CACHE_DIR="$work/caches" HALO3_DATA="$work/data"
export HALO3_METAL_WARM_CACHE=0 HALO3_METAL_KEY_PREWARM=0 MTL_DEBUG_LAYER=1
failed=0
for period in 4 1 0; do
  HALO3_METAL_PASS_TRACE=$period "$work/pass_trace_test" 2>&1 | tee "$work/period-$period.txt" || failed=1
  if grep -q "aborted due to an error\|failed assertion" "$work/period-$period.txt"; then failed=1; fi
done
exit "$failed"
