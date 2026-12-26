#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$here/pack_test_flags.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export HALO3_DATA="$work/data"
export HALO3_METAL_BINARY_ARCHIVE=0 HALO3_METAL_WARM_CACHE=0 HALO3_METAL_STATS=1 MTL_DEBUG_LAYER=1
unset HALO3_METAL_TESSELLATION
failed=0

main() {
  compile_backend
  link_test xenos_tessellation_test
  link_test pack_water_test
  run_test HALO3_METAL_ASYNC_PIPELINES=0 "$work/xenos_tessellation_test" "$work"
  run_test HALO3_METAL_ASYNC_PIPELINES=0 HALO3_METAL_TESSELLATION=1 "$work/pack_water_test" ready "$work"
  run_test HALO3_METAL_PIPELINE_WAIT_MS=0 HALO3_METAL_TESSELLATION=1 "$work/pack_water_test" pending "$work"
  run_test HALO3_METAL_ASYNC_PIPELINES=0 HALO3_METAL_TESSELLATION=0 "$work/pack_water_test" disabled "$work"
  run_test HALO3_METAL_ASYNC_PIPELINES=0 HALO3_METAL_TESSELLATION=00 "$work/pack_water_test" disabled "$work"
  run_test HALO3_METAL_ASYNC_PIPELINES=0 HALO3_METAL_TESSELLATION=1 "$work/pack_water_test" changed "$work"
  run_test HALO3_METAL_ASYNC_PIPELINES=0 "$work/pack_water_test" unasked "$work"
  run_test HALO3_METAL_ASYNC_PIPELINES=0 HALO3_METAL_TESSELLATION= "$work/pack_water_test" unasked "$work"
  if [ $# -eq 2 ]; then
    run_test HALO3_METAL_ASYNC_PIPELINES=0 HALO3_METAL_MSL_ARCHIVE="$2" "$work/pack_water_test" pack "$1"
  fi
  return "$failed"
}

compile_backend() {
  local source
  for source in "$port"/sdk/d3d/metal_*.mm; do
    compile "$source" -fobjc-arc
  done
  for source in sdk/d3d/gpu_backend.cpp sdk/d3d/xenos_vertex.cpp data/geometry_swap.cpp shaders/shader_pack.cpp \
    tools/metal/pack_inflate.cpp; do
    compile "$port/$source"
  done
}

compile() {
  local source=$1
  shift
  "${CXX:-clang++}" "${game_flags[@]}" -fno-threadsafe-statics "$@" -c "$source" -o "$work/$(basename "$source").o"
}

link_test() {
  compile "$here/$1.cpp"
  "${CXX:-clang++}" "$work"/{metal_,gpu_backend,xenos_vertex,geometry_swap,shader_pack,pack_inflate}*.o "$work/$1.cpp.o" \
    -mmacosx-version-min=13.0 -framework Foundation -framework Metal -framework QuartzCore -framework AppKit -lz \
    -Wl,-dead_strip -Wl,-no_fixup_chains -Wl,-undefined,dynamic_lookup -o "$work/$1"
}

run_test() {
  local log="$work/log.txt"
  echo "== ${*##*/}"
  rm -rf "$work/caches"
  env HALO3_METAL_CACHE_DIR="$work/caches" "$@" 2>&1 | tee "$log" || failed=1
  ! grep -q "aborted due to an error\|failed assertion" "$log" || failed=1
}

main "$@"
