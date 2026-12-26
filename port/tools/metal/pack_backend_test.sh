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
  HALO3_METAL_ASYNC_PIPELINES=0 "$work/pack_backend_test" "${2:-$work/unseeded.pack}" 2>&1 | tee "$work/$1.txt"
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

record_count() {
  echo $((($(stat -f %z "$1") - header_bytes) / $(record_bytes)))
}

link_pack() {
  ln -s "$(cd "$(dirname "$pack")" && pwd)/$(basename "$pack")" "$work/$1.pack"
}

patched_list() {
  local patched="$work/patched-list-$1"
  shift
  cp "$work/first-list" "$patched"
  while [ $# -ge 2 ]; do
    printf '%b' "$2" | dd of="$patched" bs=1 seek="$1" conv=notrunc 2>/dev/null
    shift 2
  done
  echo "$patched"
}

denormalised_list() {
  local denormalised="$work/denormalised-list"
  python3 - "$work/first-list" "$denormalised" "$header_bytes" "$(record_bytes)" <<'PY'
import sys

source, target = sys.argv[1], sys.argv[2]
header_bytes, record_bytes = int(sys.argv[3]), int(sys.argv[4])
key_bytes, layout_offset = 200, 16
records = bytearray(open(source, "rb").read())
first_record_end = header_bytes + record_bytes
records[first_record_end - 1] = 1
layout = 14695981039346656037
for byte in records[header_bytes + key_bytes:first_record_end]:
    layout = ((layout ^ byte) * 1099511628211) % 2**64
layout_at = header_bytes + layout_offset
records[layout_at:layout_at + 8] = layout.to_bytes(8, "little")
open(target, "wb").write(records)
PY
  echo "$denormalised"
}

run_with_seed() {
  local name=$1 seed=$2
  link_pack "$name"
  cp "$seed" "$work/$name.pack.pipeline-keys"
  HALO3_METAL_CACHE_DIR="$work/$name-caches" run_test "$name" "$work/$name.pack"
}

"${CXX:-clang++}" "${game_flags[@]}" -fno-threadsafe-statics -fobjc-arc "$here/pack_backend_test.mm" \
  "$port"/sdk/d3d/metal_*.mm "$port/sdk/d3d/gpu_backend.cpp" "$port/sdk/d3d/xenos_vertex.cpp" \
  "$port/data/geometry_swap.cpp" "$port/shaders/shader_pack.cpp" "$here/pack_inflate.cpp" -framework Foundation \
  -framework Metal -framework QuartzCore -framework AppKit -lz -Wl,-dead_strip -Wl,-undefined,dynamic_lookup \
  -o "$work/pack_backend_test"
export HALO3_METAL_MSL_ARCHIVE="$archive" HALO3_METAL_CACHE_DIR="$work/caches" HALO3_DATA="$work/data"
export HALO3_METAL_BINARY_ARCHIVE=${HALO3_METAL_BINARY_ARCHIVE:-0}
export HALO3_METAL_WARM_CACHE=0 HALO3_METAL_STATS=1 MTL_DEBUG_LAYER=1

link_pack unseeded
run_test first
cp "$list" "$work/first-list"
run_test second
grep -q "prewarmed [1-9]" "$work/second.txt" || fail "the second run prewarms the pipelines the first one listed"

tear_list
[ "$(partial_record_bytes)" -ne 0 ] || fail "the list is torn in the middle of a record"
run_test torn
[ "$(partial_record_bytes)" -eq 0 ] || fail "a run that appends to a torn list leaves whole records"
run_test mended
[ "$(prewarmed_count mended)" -eq "$(prewarmed_count second)" ] ||
  fail "the run after a torn list prewarms $(prewarmed_count mended), not the $(prewarmed_count second) of a whole list"

run_with_seed seeded "$work/first-list"
[ "$(prewarmed_count first)" -lt "$(prewarmed_count seeded)" ] ||
  fail "a first run with the pack's seed list prewarms $(prewarmed_count seeded), no more than the $(prewarmed_count first) of a run without it"
[ "$(prewarmed_count seeded)" -eq "$(prewarmed_count second)" ] ||
  fail "a first run with the pack's seed list prewarms $(prewarmed_count seeded), not the $(prewarmed_count second) of a second run"

HALO3_METAL_CACHE_DIR="$work/seeded-caches" run_test after_seeded
[ "$(prewarmed_count after_seeded)" -eq "$(prewarmed_count second)" ] ||
  fail "the run after a seeded one prewarms $(prewarmed_count after_seeded) without the seed, not the $(prewarmed_count second) the seed listed"

version_offset=4
run_with_seed misseeded "$(patched_list other-version "$version_offset" '\x7f')"
[ "$(prewarmed_count misseeded)" -eq "$(prewarmed_count first)" ] ||
  fail "a seed list of another layout adds pipelines: $(prewarmed_count misseeded) prewarmed, $(prewarmed_count first) without it"
grep -q "seed list .* is ignored" "$work/misseeded.txt" || fail "a seed list of another layout is reported"

record_offset() {
  echo $((header_bytes + $1 * $(record_bytes) + $2))
}

topology_class=32
color_format=36
blend_enable=52
unknown_class='\x0b' unknown_format='\x03' integer_format='\x49' off='\x00' on='\x01'
run_with_seed damaged "$(patched_list damaged \
  "$(record_offset 0 $topology_class)" "$unknown_class" \
  "$(record_offset 1 $color_format)" "$unknown_format" \
  "$(record_offset 2 $color_format)" "$integer_format" "$(record_offset 2 $blend_enable)" "$off" \
  "$(record_offset 3 $color_format)" "$integer_format" "$(record_offset 3 $blend_enable)" "$on")"
[ "$(prewarmed_count damaged)" -eq $(($(prewarmed_count second) - 3)) ] ||
  fail "a seed list with three keys no draw gives prewarms $(prewarmed_count damaged), not the other $(($(prewarmed_count second) - 3))"

HALO3_METAL_CACHE_DIR="$work/damaged-caches" run_test after_damaged
[ "$(prewarmed_count after_damaged)" -eq "$(prewarmed_count second)" ] ||
  fail "the run after a seed with a pipeline that does not build prewarms $(prewarmed_count after_damaged), not $(prewarmed_count second): it was listed"
grep -q "700 more from the pack's seed list, 3 records refused" "$work/damaged.txt" ||
  fail "the prewarm line counts the three seed records that were refused"
grep -q "of the pack's seed list was not built" "$work/damaged.txt" ||
  fail "a seeded pipeline that does not build is named in the log"
grep -q "0 records refused" "$work/second.txt" || fail "a whole list has no refused record"

run_with_seed denormalised "$(denormalised_list)"
[ "$(prewarmed_count denormalised)" -eq "$(prewarmed_count second)" ] ||
  fail "a seed record with padding set in its recipe prewarms $(prewarmed_count denormalised), not $(prewarmed_count second)"
[ "$(record_count "$work/denormalised-caches/metal3-pack-pipeline-keys.bin")" -eq "$(record_count "$work/first-list")" ] ||
  fail "a seed record with padding set in its recipe is listed twice: $(record_count "$work/denormalised-caches/metal3-pack-pipeline-keys.bin") records, not the $(record_count "$work/first-list") of the seed"

HALO3_METAL_VERTEX_FETCH=quick HALO3_METAL_CACHE_DIR="$work/fetch-caches" run_test unknown_fetch
grep -q "HALO3_METAL_VERTEX_FETCH=quick is not a vertex fetch: native is used" "$work/unknown_fetch.txt" ||
  fail "an unknown vertex fetch is reported"

HALO3_METAL_MATH=relaxed HALO3_METAL_BINARY_ARCHIVE=1 HALO3_METAL_CACHE_DIR="$work/relaxed-caches" run_test relaxed
[ -e "$work/relaxed-caches/metal3-pack-pipelines-v1-relaxed-power-exp2.bin" ] ||
  fail "a relaxed run writes no binary archive named after its compile variant: $(ls "$work/relaxed-caches" | tr '\n' ' ')"
[ ! -e "$work/relaxed-caches/metal3-pack-pipelines-v1.bin" ] ||
  fail "a relaxed run writes the binary archive of the default compile variant"
HALO3_METAL_BINARY_ARCHIVE=1 HALO3_METAL_CACHE_DIR="$work/default-caches" run_test default_archive
[ -e "$work/default-caches/metal3-pack-pipelines-v1.bin" ] ||
  fail "a run of the default compile variant keeps the archive name it had: $(ls "$work/default-caches" | tr '\n' ' ')"
