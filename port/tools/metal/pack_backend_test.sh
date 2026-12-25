#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
port="$here/../.."
pack=${1:?usage: pack_backend_test.sh <version 2 pack> <MSL archive>}
archive=${2:?usage: pack_backend_test.sh <version 2 pack> <MSL archive>}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
flags=(-std=c++17 -O1 -fno-exceptions -fno-rtti -fno-strict-aliasing -fno-threadsafe-statics -fwrapv
  -mmacosx-version-min=13.0 -DHALO3_64BIT=1 -include "$port/sdk/runtime/port_abi.h" -I"$port/../third_party" -w)
"${CXX:-clang++}" "${flags[@]}" -fobjc-arc "$here/pack_backend_test.mm" "$port"/sdk/d3d/metal_*.mm \
  "$port/sdk/d3d/gpu_backend.cpp" "$port/sdk/d3d/xenos_vertex.cpp" "$port/data/geometry_swap.cpp" \
  "$port/shaders/shader_pack.cpp" -framework Foundation -framework Metal -framework QuartzCore -framework AppKit \
  -lz -Wl,-dead_strip -Wl,-undefined,dynamic_lookup -o "$work/pack_backend_test"
export HALO3_METAL_MSL_ARCHIVE="$archive" HALO3_METAL_CACHE_DIR="$work/caches" HALO3_DATA="$work/data"
export HALO3_METAL_BINARY_ARCHIVE=${HALO3_METAL_BINARY_ARCHIVE:-0}
export HALO3_METAL_WARM_CACHE=0 HALO3_METAL_STATS=1 MTL_DEBUG_LAYER=1
for run in first second; do
  echo "$run run"
  HALO3_METAL_ASYNC_PIPELINES=0 "$work/pack_backend_test" "$pack" 2>&1 | tee "$work/$run.txt"
  ! grep -q "aborted due to an error\|failed assertion" "$work/$run.txt"
done
grep -q "prewarmed [1-9]" "$work/second.txt"
