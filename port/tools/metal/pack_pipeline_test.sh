#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$here/pack_test_flags.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"${CXX:-clang++}" "${unit_flags[@]}" "$here/pack_pipeline_test.mm" "$port/sdk/d3d/metal_pack_pipeline.mm" \
  "$port/sdk/d3d/metal_pack_bind.mm" "$port/sdk/d3d/xenos_vertex.cpp" "$port/data/geometry_swap.cpp" \
  -o "$work/pack_pipeline_test"
MTL_DEBUG_LAYER=1 "$work/pack_pipeline_test"
