#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
port="$here/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"${CXX:-clang++}" -std=c++17 -O1 -fno-exceptions -fno-rtti -fno-strict-aliasing -fwrapv -mmacosx-version-min=13.0 \
  -DHALO3_64BIT=1 -include "$port/sdk/runtime/port_abi.h" -I"$port/../third_party" \
  -Wl,-dead_strip -Wl,-no_fixup_chains -Wl,-undefined,dynamic_lookup "$here/pack_frontend_test.cpp" \
  "$port/sdk/d3d/gpu_backend.cpp" "$port/sdk/d3d/xenos_vertex.cpp" "$port/data/geometry_swap.cpp" -o "$work/pack_frontend_test"
"$work/pack_frontend_test"
