# Halo 3 for macOS

Native **macOS Apple Silicon** port of **Halo 3** with a native **Metal** renderer, compiled directly from C++ game source with a clean-room Xbox 360 SDK replacement and load-time retail `.map` conversion. This repository targets macOS only.

No proprietary game assets or Microsoft XDK files are included. Supply your own retail Xbox 360 Halo 3 disc as an ISO or extracted folder containing `default.xex` and `maps/`, plus an optional **Halo 3: ODST Disc 2** ISO for all 13 multiplayer DLC maps.

## Highlights

- **Platform:** macOS 13+ on Apple Silicon (arm64), delivered as `Halo 3.app` inside a `.dmg`.
- **Graphics:** Native Metal renderer (no Vulkan, no MoltenVK). Xenos shader microcode from your retail disc is translated ahead of time (`port/tools/xenos_spirv`, SPIR-V ABI 5) and compiled to Metal at first-run setup.
- **Performance goal:** sustained 60 fps at native resolution on a MacBook Air M1 (2560x1600). This is a target under active work, not yet achieved.
- **High frame rate:** 30, 60, 120, 144, 240 FPS, or uncapped rendering with bit-exact 30 Hz simulation and 240 Hz Saved Film determinism.
- **Controls and split-screen:** Raw mouse input, MCC Modern and Classic presets, full keyboard/mouse rebinding across gameplay, vehicles, Forge, Theater, and menus, plus 1-4 player local split-screen and controllers.
- **Multiplayer and media:** System Link over UDP, SlopBox Live, voice chat, Theater films/clips/screenshots, Bink video, and XMA2 audio.

## Install & Play

Open `Halo3-macOS-arm64.dmg` and drag **Halo 3.app** to Applications (macOS 13+, native Metal renderer). The app is ad-hoc signed: on first launch right-click it and choose **Open**, or run `xattr -dr com.apple.quarantine "/Applications/Halo 3.app"`. Select your retail Halo 3 ISO or extracted disc folder; the launcher prepares it under `~/Library/Application Support/Halo3/`. No game data ships in the DMG.

## Configuration & Controls

Settings save automatically to `halo3.ini` under `~/Library/Application Support/Halo3/`. Open **Start Menu > Settings** in-game with `F1` in menus, `Esc` in play, or `Home` / `` ` `` for the Guide.

Common CLI flags (pass `--help` for all options):

| Flag | Description |
|---|---|
| `--iso PATH` / `--disc PATH` | Retail `.iso` or extracted disc directory (`HALO3_DISC`) |
| `--data PATH` | Saves, profiles, `dlc/`, and caches |
| `--res WxH` | Render resolution |
| `--window-mode MODE` | `windowed`, `borderless`, or `fullscreen` |
| `--fps N` | Frame rate cap |
| `--players 1..4` / `--coop-4p` | Local split-screen and 4-player Campaign co-op |
| `--live URL` / `--lan` | Online server URL or System Link LAN |

## Building from Source

Native macOS (Apple Silicon, Metal renderer) builds the app bundle and DMG with Homebrew tools:

```bash
brew install llvm@22 lld@22 cmake ninja odin inkscape
python3 -m pip install Pillow fontTools
cmake -S port/build -B build-pc/macos -G Ninja \
  --toolchain $PWD/port/build/toolchains/aarch64-apple-darwin.cmake \
  -DCMAKE_C_COMPILER=$(brew --prefix llvm@22)/bin/clang \
  -DCMAKE_CXX_COMPILER=$(brew --prefix llvm@22)/bin/clang++ \
  -DCMAKE_BUILD_TYPE=Release -DHALO3_RETAIL_PE=/path/to/default.pe
ninja -C build-pc/macos halo3 halo3_app   # build-pc/macos/Halo 3.app
ninja -C build-pc/macos halo3_dmg         # build-pc/macos/Halo3-macOS-arm64.dmg (+ .sha256)
```

Optional: `-DHALO3_TOOLS_DIR=` points at prebuilt `xiso`/`xex2pe`/`shaderpack`; `HALO3_NAVMESH_DIR` adds bot navmeshes.

Shader pack from your retail disc (the app's first-run setup does this for you):

```bash
odin build port/tools/shaderpack -o:speed -out:build-pc/shaderpack
build-pc/shaderpack --xenos --xenos-abi 5 --all --executable /path/to/default.pe \
  --maps-dir /path/to/maps --out halo3_shaders_xenos.pack
```

## Repository Layout

| Path | Description |
|---|---|
| `source/` | Halo 3 Blam! engine and game C++ source (`.h` and `.cpp` organized by subsystem) |
| `third_party/` | Middleware and console libraries (`havok`, `bink`, `zlib`, `recastnavigation`, `xdk`) |
| `port/app/` | PC title features (mouse UI, high-Hz interpolation, bots, Guide, HD logos) and menu assets |
| `port/sdk/` | Clean-room Xbox 360 SDK replacement: Metal renderer, audio, Bink, input, kernel, networking, VMX, XAM, XHV |
| `port/data/` | Load-time `.map` endian swapper, texture untiler/transcoder, and HD fonts |
| `port/shaders/` | Shader pack loader and Xenos SPIR-V ABI header |
| `port/build/` | CMake/Ninja build, the macOS toolchain file, stage-1 linker, and retail PE symbol tables (`symbols/`) |
| `port/packaging/` | macOS launcher, app bundle, and DMG scripts (`port/packaging/macos/`) and the app icon |
| `port/tools/` | Build tools: `shaderpack`, `xenos_spirv`, `xex2pe`, `xiso`, `extract-odst-dlc`, `stubgen`, `datagen`, `macho`, `metal` |

## Origin

This codebase began as a 100% byte-matching decompilation of retail Xbox 360 **Halo 3** (`4D5307E6`, 17,945 functions across 1,095 translation units, 0 post-header byte differences against retail `default.pe`). Active development is now exclusively on this native macOS port.
