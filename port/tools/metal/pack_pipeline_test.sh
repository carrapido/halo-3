#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$here/pack_test_flags.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

uses_availability_checks() {
  local source found=1
  for source in "$port"/sdk/d3d/*.mm "$port"/sdk/d3d/*.h; do
    perl -0pe 's{/\*.*?\*/|//[^\n]*}{}gs' "$source" |
      grep -HE --label="$source" '(@available|__builtin_available) *\(' && found=0
  done
  return "$found"
}

if uses_availability_checks; then
  echo "FAIL the game's link has no __isPlatformVersionAtLeast: probe with respondsToSelector"
  exit 1
fi
"${CXX:-clang++}" "${unit_flags[@]}" "$here/pack_pipeline_test.mm" "$port/sdk/d3d/metal_pack_pipeline.mm" \
  "$port/sdk/d3d/metal_pack_bind.mm" "$port/sdk/d3d/xenos_vertex.cpp" "$port/data/geometry_swap.cpp" \
  -o "$work/pack_pipeline_test"
MTL_DEBUG_LAYER=1 "$work/pack_pipeline_test"
