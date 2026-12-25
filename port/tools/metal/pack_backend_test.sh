#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$here/pack_test_flags.sh"
pack=${1:?usage: pack_backend_test.sh <version 2 pack> <MSL archive>}
archive=${2:?usage: pack_backend_test.sh <version 2 pack> <MSL archive>}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
list="$work/caches/metal3-pack-pipeline-keys.bin"
header_bytes=16
whole_records_kept=20

fail() {
  echo "FAIL $1"
  exit 1
}

run_test() {
  echo "$1 run"
  HALO3_METAL_ASYNC_PIPELINES=0 "$work/pack_backend_test" "$pack" 2>&1 | tee "$work/$1.txt"
  if grep -q "aborted due to an error\|failed assertion" "$work/$1.txt"; then
    fail "the $1 run tripped the Metal validation layer"
  fi
}

record_bytes() {
  od -An -tu4 -j8 -N4 "$list" | tr -d ' '
}

tear_list() {
  local kept=$((header_bytes + whole_records_kept * $(record_bytes) + $(record_bytes) / 2))
  head -c "$kept" "$list" >"$work/torn-list"
  mv "$work/torn-list" "$list"
}

partial_record_bytes() {
  echo $((($(stat -f %z "$list") - header_bytes) % $(record_bytes)))
}

prewarmed_count() {
  sed -n 's/.*prewarmed [0-9]* of \([0-9]*\) .*/\1/p' "$work/$1.txt"
}

"${CXX:-clang++}" "${game_flags[@]}" -fno-threadsafe-statics -fobjc-arc "$here/pack_backend_test.mm" \
  "$port"/sdk/d3d/metal_*.mm "$port/sdk/d3d/gpu_backend.cpp" "$port/sdk/d3d/xenos_vertex.cpp" \
  "$port/data/geometry_swap.cpp" "$port/shaders/shader_pack.cpp" "$here/pack_inflate.cpp" -framework Foundation \
  -framework Metal -framework QuartzCore -framework AppKit -lz -Wl,-dead_strip -Wl,-undefined,dynamic_lookup \
  -o "$work/pack_backend_test"
export HALO3_METAL_MSL_ARCHIVE="$archive" HALO3_METAL_CACHE_DIR="$work/caches" HALO3_DATA="$work/data"
export HALO3_METAL_BINARY_ARCHIVE=${HALO3_METAL_BINARY_ARCHIVE:-0}
export HALO3_METAL_WARM_CACHE=0 HALO3_METAL_STATS=1 MTL_DEBUG_LAYER=1

run_test first
run_test second
grep -q "prewarmed [1-9]" "$work/second.txt" || fail "the second run prewarms the pipelines the first one listed"

tear_list
[ "$(partial_record_bytes)" -ne 0 ] || fail "the list is torn in the middle of a record"
run_test torn
[ "$(partial_record_bytes)" -eq 0 ] || fail "a run that appends to a torn list leaves whole records"
run_test mended
[ "$(prewarmed_count mended)" -eq "$(prewarmed_count second)" ] ||
  fail "the run after a torn list prewarms $(prewarmed_count mended), not the $(prewarmed_count second) of a whole list"
