# macOS (Apple Silicon) support with a native Metal renderer

Hi Aaron! Following up on your reply on X: thanks for being open to merging this. This issue is written so that both people and coding agents can review it. Every claim below has a file path or a command you can check.

## TL;DR
- Native macOS port for Apple Silicon: native **Metal** GPU backend (no MoltenVK), plus a Cocoa launcher and a DMG.
- **Strictly additive.** Linux, Windows, Android and the Vulkan backend build and behave exactly as today. Every change outside macOS-only files is behind `__APPLE__`, the Metal backend kind, or the macOS block of `port/build/CMakeLists.txt`.
- **Bring your own disc.** No game data is shipped. The launcher extracts the player's ISO and builds the Metal shaders on their Mac in about 30 s.
- **Delivery:** a chain of 6 PRs. Each one builds on its own and is reviewable alone.

## Status (MacBook Air M1, 7-core GPU, 8 GB)
| Resolution | Result |
|---|---|
| 1920x1080 | Runs very well, around 60 fps, comfortably playable |
| 2560x1600 (native) | Menus ~31 ms GPU per frame; gameplay ~25–35 fps (personal stretch goal, work ongoing) |

Intros, menus, campaign and multiplayer render correctly. Metal validation layer: 0 errors from boot to menu.

## Design invariants (what a reviewer or agent should check)
1. **No behaviour change off macOS.** Hunks in shared files are guarded by `#ifdef __APPLE__`, by `caps.kind == k_gpu_backend_metal`, or by `if(HALO3_PORT_TARGET STREQUAL "macos")`.
2. **Upstream names kept.** `vulkan_device.cpp`, `*_linux.c` and `port_vk_*` are unchanged. No renames or deletions of other platforms' code.
3. **No game data in the repo or the DMG.** No `.map`, `.xex`, `.pe`, `.pack` or `.bik`. Stage-1 `datagen` copies 0 retail data rows into the macOS binary.
4. **Metal runs ABI 5 Xenos packs only.** ABI 6 stays Vulkan-only. Rect lists are expanded on the CPU, because Metal has no geometry stage. Tessellated water is skipped for now.

## PR chain
| # | Scope | Main paths | Shared-file hunks |
|---|---|---|---|
| 1 | macOS build fixes | `port/build/CMakeLists.txt` (macOS block), `port/build/link-stage1.sh` (bash 3.2 empty arrays), `port/sdk/kernel/tag_address.c` (register the Mach-O image as guest memory) | `__APPLE__` / macOS block only |
| 2 | Native Metal backend + SPIR-V → MSL | `port/sdk/d3d/metal_*.mm`, `metal_internal.h`, `metal_bind.h`, `port/tools/metal/shaders.py`; Metal gating in `vulkan_device.cpp` / `gpu_backend.cpp` | Metal-kind only |
| 3 | macOS app, launcher, DMG | `port/packaging/macos/*`, CMake `halo3_app` / `halo3_dmg`, README macOS section | macOS block only |
| 4 | macOS runtime | Secure Transport TLS and Core Audio mic under `__APPLE__` in `live_linux.c` / `xhv_capture_linux.c`; guide input, native resolution and display clock in `window_macos.mm` | `__APPLE__` only |
| 5 | Metal performance | Frontend changes gated to Metal: single-tile UI shell, storage-on-first-compute-write, resolve handoff, display-synced pacing | Metal-kind only |
| 6 | *(optional)* menu panels on non-16:9 screens | `source/interface/c_gui_bitmap_widget.cpp` | **Affects all platforms**; please judge separately |

## How to verify (macOS)
```bash
brew install llvm@22 lld@22 cmake ninja odin spirv-cross inkscape
python3 -m pip install Pillow fontTools
cmake -S port/build -B build-pc/macos -G Ninja \
  --toolchain port/build/toolchains/aarch64-apple-darwin.cmake \
  -DCMAKE_C_COMPILER=/opt/homebrew/opt/llvm@22/bin/clang \
  -DCMAKE_CXX_COMPILER=/opt/homebrew/opt/llvm@22/bin/clang++ \
  -DCMAKE_BUILD_TYPE=Release -DHALO3_RETAIL_PE=/path/to/default.pe
ninja -C build-pc/macos halo3_dmg   # -> build-pc/macos/Halo3-macOS-arm64.dmg
```
Useful runtime switches: `HALO3_METAL_STATS=1` (frame timings), `HALO3_METAL_CAPTURE_FRAME=N` (writes `/tmp/halo3_frame_N.ppm`), `MTL_HUD_ENABLED=1`.

## How to verify (other platforms)
I can't build Linux or Windows here. Your container build (`port/build/container/build.sh linux|windows`) on each PR branch is the check that matters. The audit is `git diff <base> -- $(git diff --name-only <base> | grep -v -e macos -e metal_)`: every remaining hunk should be guarded as described above.

## Questions
1. Are you OK carrying a second GPU backend (Metal) alongside Vulkan?
2. Does the PR split above work for you, or would you prefer a different one?
3. Should PR 6 (non-16:9 menu panels) be proposed at all, or kept out?

Happy to adapt anything to how you maintain the repo.
