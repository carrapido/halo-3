#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
modules=${1:?usage: vertex_fetch_test.sh <directory of .metal modules (shaders.py --cache)>}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"${CXX:-clang++}" -std=c++20 -O2 -fobjc-arc -Wall -Wextra -mmacosx-version-min=15.0 -framework Foundation -framework Metal \
  "$here/vertex_fetch_test.mm" "$here/../../sdk/d3d/metal_vertex_fetch.mm" -o "$work/vertex_fetch_test"
shards=${SHARDS:-4}
pids=()
for ((i = 0; i < shards; i++)); do
  "$work/vertex_fetch_test" "$modules" "$i" "$shards" &
  pids+=($!)
done
failed=0
for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
exit "$failed"
