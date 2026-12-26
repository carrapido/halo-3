#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$here/pack_test_flags.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"${CXX:-clang++}" "${game_flags[@]}" -fno-threadsafe-statics -fobjc-arc "$here/color_load_fuzz_test.mm" \
  "$port"/sdk/d3d/metal_*.mm "$port/sdk/d3d/gpu_backend.cpp" "$port/sdk/d3d/xenos_vertex.cpp" \
  "$port/data/geometry_swap.cpp" "$port/data/texture_convert.cpp" "$port/shaders/shader_pack.cpp" \
  "$here/pack_inflate.cpp" -framework Foundation -framework Metal -framework QuartzCore -framework AppKit -lz \
  -Wl,-dead_strip -Wl,-no_fixup_chains -Wl,-undefined,dynamic_lookup -o "$work/color_load_fuzz_test"
export HALO3_METAL_CACHE_DIR="$work/caches" HALO3_DATA="$work/data" HALO3_METAL_WARM_CACHE=0 MTL_DEBUG_LAYER=1
first_seed=1 last_seed=200 failures=0

outcome_of() {
  local color_load=$1 is_version_3=$2 scale=$3
  HALO3_METAL_COLOR_LOAD=$color_load "$work/color_load_fuzz_test" $first_seed $last_seed "$is_version_3" "$scale"
}

in_pass_loads() {
  sed -n 's/^in-pass loads \([0-9]*\),.*/\1/p' "$1"
}

for variant in "0 1" "1 1" "0 2"; do
  read -r is_version_3 scale <<<"$variant"
  outcome_of 0 "$is_version_3" "$scale" >"$work/before"
  outcome_of 1 "$is_version_3" "$scale" 2>&1 >"$work/inside" | tee "$work/inside-log" >&2
  loads=$(in_pass_loads "$work/inside-log")
  if [ "${loads:-0}" -eq 0 ]; then
    echo "FAIL version 3 pack $is_version_3, scale $scale: no load happened inside a pass"
    failures=$((failures + 1))
  elif diff "$work/before" "$work/inside"; then
    echo "ok   version 3 pack $is_version_3, scale $scale: $(wc -l <"$work/before") results are the same on both routes, $loads loads inside a pass"
  else
    echo "FAIL version 3 pack $is_version_3, scale $scale"
    failures=$((failures + 1))
  fi
done
exit $((failures > 0))
