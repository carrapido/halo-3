#!/usr/bin/env bash
# port/build/link-stage1.sh macos BUILD_DIR RETAIL_PE ARCH STUB_COMPILER SDK MINIMUM_MACOS: the stage-1 link
# (glue; the analysis is port/tools/stubgen).
#   1. trial link of the game and runtime objects, keeping going past undefined symbols, to list them;
#   2. stubgen defines each one (functions report their name and stop; data is zeroed storage, and data with retail
#      values is poisoned: port/tools/datagen surveys this link's data stubs in RETAIL_PE, the retail image);
#   3. the final link with the stubs: BUILD_DIR/halo3 (Mach-O arm64).
# Duplicate definitions are allowed for now (the Xbox build places by address; see port/GAME-CHANGES.md).
# Work files: BUILD_DIR/stage1/. Runs under macOS /bin/bash 3.2 (set -u: empty arrays expand as ${a[@]+"${a[@]}"}).
set -euo pipefail
target=$1 build=$(cd "$2" && pwd) retail=$3 arch=${4:-aarch64}
if [ "$target" != macos ]; then
  echo "link-stage1: unknown target $target (only macos is supported)" >&2; exit 2
fi
stub_compiler=$5 sdk=$6 minimum=$7
port=$(cd "$(dirname "$0")/.." && pwd)
out=$build/stage1
mkdir -p "$out"
if [ ! -f "$retail" ]; then
  echo "link-stage1: no retail image at $retail (configure with -DHALO3_RETAIL_PE=...): data stubs cannot be poisoned" >&2
  exit 1
fi

for tool in stubgen datagen; do
  if [ ! -x "$build/tools/$tool" ] || [ "$port/tools/$tool/main.odin" -nt "$build/tools/$tool" ]; then
    mkdir -p "$build/tools"
    odin build "$port/tools/$tool" -out:"$build/tools/$tool" -o:speed
  fi
done
stubgen=$build/tools/stubgen

# The objects of the current CMake targets (BUILD_DIR/stage1-objects.txt, written by CMakeLists.txt), never a scan of
# the object directories, which keep the objects of renamed or deleted sources. The SDK units the port replaces
# (sdk-replaced-units.txt) compile with the game but are not linked.
if [ ! -f "$build/stage1-objects.txt" ]; then
  echo "link-stage1: no $build/stage1-objects.txt (re-run cmake)" >&2; exit 1
fi
grep -v '^$' "$build/stage1-objects.txt" \
  | awk -v game="$build/CMakeFiles/halo3_game.dir/" '
      FNR == NR { if ($0 !~ /^#/ && NF) units["/" $1] = 1; next }
      index($0, game) == 1 {
        unit = $0; sub(/\.(o|obj)$/, "", unit)
        for (u in units) if (substr(unit, length(unit) - length(u) + 1) == u) next
      }
      { print }' "$port/build/sdk-replaced-units.txt" - \
  | sort > "$out/objects.txt"
echo "link-stage1: $(wc -l < "$out/objects.txt") objects ($target/$arch;" \
  "$(grep -cE '^[^#[:space:]]' "$port/build/sdk-replaced-units.txt") SDK units replaced by the port left out)"

has_bitcode=0
if [ -s "$out/objects.txt" ] && grep -q 'LLVM.*bitcode' < <(file -f "$out/objects.txt" 2>/dev/null); then
  has_bitcode=1
fi

stub_target=arm64-apple-macos$minimum
format=macho-arm64; exe=$build/halo3; stubs=$out/stubs.o
macho_ld=${LD64_LLD:-ld64.lld}
# Only MS objects call the LLP64 CRT. Keep Darwin libc calls in host code.
# Two-level namespaces retain the platform dylib ordinals at runtime.
awk '{print "_"$1, "_"$2}' "$port/sdk/runtime/ms_libc_macos.map" > "$out/ms-macho.new"
echo '_main _port_game_main' >> "$out/ms-macho.new"
cmp -s "$out/ms-macho.new" "$out/ms-macho.map" || cp "$out/ms-macho.new" "$out/ms-macho.map"
objects=$out/objects-macho.txt
: > "$objects"
while IFS= read -r object; do
  case "$object" in
    */CMakeFiles/halo3_game.dir/*|*/CMakeFiles/halo3_sdk.dir/*)
      copy="$out/macho/${object#"$build/CMakeFiles/"}"
      if [[ ! "$copy" -nt "$object" || ! "$copy" -nt "$out/ms-macho.map" ]]; then
        mkdir -p "$(dirname "$copy")"
        llvm-objcopy --redefine-syms="$out/ms-macho.map" "$object" "$copy"
      fi
      object=$copy ;;
  esac
  echo "$object" >> "$objects"
done < "$out/objects.txt"
sdk_version=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["Version"])' "$sdk/SDKSettings.json")
link() {
  local output=$1; shift
  "$macho_ld" -arch arm64 -platform_version macos "$minimum" "$sdk_version" -syslibroot "$sdk" \
    -pie -o "$output" -filelist "$objects" "$@" -lSystem -lobjc -lc++ -lz \
    -framework Cocoa -framework QuartzCore -framework Metal -framework CoreGraphics -framework CoreText \
    -framework GameController -framework CoreHaptics -framework AudioUnit -framework AudioToolbox -framework CoreAudio -framework Security
}
trial_flags=(--error-limit=0)

# 1. Trial link.
link "$out/trial" ${trial_flags[@]+"${trial_flags[@]}"} > "$out/trial.log" 2>&1 || true
sed -n 's/^.*undefined symbol: //p' "$out/trial.log" | sort -u > "$out/undefined.txt"
echo "link-stage1: $(wc -l < "$out/undefined.txt") undefined symbols"

# Invoke LLVM tools in batches, preserving complete paths from the link file list.
objects_exec() {
  while IFS= read -r object; do printf '%s\0' "$object"; done < "$objects" | xargs -0 "$@"
}

# 2. Stubs.
if [ "$has_bitcode" = 1 ]; then
  : > "$out/relocs.txt"
else
  objects_exec llvm-objdump -r > "$out/relocs.txt"
fi
objects_exec llvm-nm --defined-only --extern-only --format=just-symbols 2>/dev/null | sort -u > "$out/defined.txt"
# The first stubgen run lists the stubs (stubs.tsv); datagen surveys the data among them in the retail image, so a
# datum is judged by the name this tree gives it; the second run poisons the data with retail values.
owners=$port/build/symbols/data-owners.tsv
"$stubgen" "$format" "$out/undefined.txt" "$out/relocs.txt" "$owners" "$out/defined.txt" "$out/aliases.ld" "$out/stubs.tsv" \
  > /dev/null 2> "$out/stubgen-list.log"
awk -F'\t' '$1 == "data" { print $2 }' "$out/stubs.tsv" > "$out/data-stubs.txt"
"$build/tools/datagen" survey "$out/data-stubs.txt" "$retail" "$port/.." > "$out/retail-data.tsv" 2> "$out/retail-data.log"
"$stubgen" "$format" "$out/undefined.txt" "$out/relocs.txt" "$owners" "$out/defined.txt" "$out/aliases.ld" "$out/stubs.tsv" \
  "$out/retail-data.tsv" > "$out/stubs.s"
"$stub_compiler" --target="$stub_target" -c "$out/stubs.s" -o "$stubs"

# 3. Final link.
alias_flags=()
while read -r target_name alias; do
  alias_flags+=(-alias "$target_name" "$alias")
done < "$out/aliases.ld"
link "$exe" "$stubs" ${alias_flags[@]+"${alias_flags[@]}"} -map "$out/halo3.map" > "$out/link.log" 2>&1 || { tail -20 "$out/link.log"; exit 1; }
echo "link-stage1: $exe"
