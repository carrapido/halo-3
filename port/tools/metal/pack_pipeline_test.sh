#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
port="$here/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"${CXX:-clang++}" -std=c++20 -O1 -fobjc-arc -Wall -Wextra -DPORT_MS_ABI= -mmacosx-version-min=13.0 \
  -framework Foundation -framework Metal "$here/pack_pipeline_test.mm" "$port/sdk/d3d/metal_pack_pipeline.mm" \
  "$port/sdk/d3d/metal_pack_bind.mm" "$port/sdk/d3d/xenos_vertex.cpp" "$port/data/geometry_swap.cpp" \
  -o "$work/pack_pipeline_test"
MTL_DEBUG_LAYER=1 "$work/pack_pipeline_test"
