#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$here/pack_test_flags.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"${CXX:-clang++}" "${game_flags[@]}" -Wl,-dead_strip -Wl,-no_fixup_chains -Wl,-undefined,dynamic_lookup \
  "$here/pack_frontend_test.cpp" "$port/sdk/d3d/gpu_backend.cpp" "$port/sdk/d3d/xenos_vertex.cpp" \
  "$port/data/geometry_swap.cpp" -o "$work/pack_frontend_test"
"$work/pack_frontend_test"
