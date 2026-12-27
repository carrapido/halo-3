# Halo 3 for macOS

Native **macOS Apple Silicon** port of **Halo 3** with a native **Metal** renderer, compiled directly from C++ game source with a clean-room Xbox 360 SDK replacement and load-time retail `.map` conversion. This repository targets macOS only.

No proprietary game assets or Microsoft XDK files are included. Supply your own retail Xbox 360 Halo 3 disc as an ISO or extracted folder containing `default.xex` and `maps/`, plus an optional **Halo 3: ODST Disc 2** ISO for all 13 multiplayer DLC maps.

## Highlights

- **Platform:** macOS 13+ on Apple Silicon (arm64), delivered as `Halo 3.app` inside a `.dmg`.
- **Graphics:** Native Metal renderer (no Vulkan, no MoltenVK). Xenos shader microcode from your retail disc is translated ahead of time (`port/tools/xenos_spirv`, SPIR-V ABI 5) and compiled to Metal at first-run setup.
- **Performance goal:** a perfectly paced 30 fps lock at native resolution on a MacBook Air M1 (2560x1600), with GPU headroom in menus and gameplay. This is a target under active work, not yet achieved in gameplay.
- **Frame rate:** unlocked by default (the display paces it, up to its refresh rate; variable-refresh displays included), or a cap of 30 (locked to every 2nd refresh of a 60 Hz display, the console's cadence), 60, 120, 144, 240, always with bit-exact 30 Hz simulation and 240 Hz Saved Film determinism.
- **Controls and split-screen:** Raw mouse input, MCC Modern and Classic presets, full keyboard/mouse rebinding across gameplay, vehicles, Forge, Theater, and menus, plus 1-4 player local split-screen and controllers.
- **Multiplayer and media:** System Link over UDP, SlopBox Live, voice chat, Theater films/clips/screenshots, Bink video, and XMA2 audio.

## Install & Play

Open `Halo3-macOS-arm64.dmg` and drag **Halo 3.app** to Applications (macOS 13+, native Metal renderer). The app is ad-hoc signed: on first launch right-click it and choose **Open**, or run `xattr -dr com.apple.quarantine "/Applications/Halo 3.app"`. Select your retail Halo 3 ISO or extracted disc folder; the launcher prepares it under `~/Library/Application Support/Halo3/`. No game data ships in the DMG.

## Configuration & Controls

Settings save automatically to `halo3.ini` under `~/Library/Application Support/Halo3/`. Open **Start Menu > Settings** in-game with `F1` in menus, `Esc` in play, or `Home` / `` ` `` for the Guide.

Frame rate (`[display] fps_cap` in `halo3.ini`, **Start Menu > Settings > FPS Cap**, `HALO3_FPS`, `--fps`): the default `0` leaves it unlocked, with vsync `auto` on, so frames come as fast as the GPU and the display allow. `30` locks it: the game's frame clock follows the display's refresh (a display link) and every frame is shown for exactly two refreshes of a 60 Hz panel (33.3 ms), with no judder as long as the GPU keeps each frame under 33.3 ms. A cap that divides the refresh (60 on 60 Hz, 60 or 120 on 120 Hz) is paced the same way. `HALO3_DISPLAY_CLOCK=0` goes back to the software frame clock.

Shader packs: the game draws with the Xenos pack that first-run setup builds (`shaders/halo3_shaders.pack` under `~/Library/Application Support/Halo3/`). An optional **Performance pack** (shader pack version 2) goes in `~/Library/Application Support/Halo3/shaders/halo3_shaders_performance.pack`. The launcher translates it to Metal at the next **Play**, into the same archive as the Xenos shaders (`shaders/halo3_xenos.msl.pack`), and again after the file is replaced or removed. Once the archive holds its modules, the app draws with the Performance pack: the launcher names it to the game at **Play** (`HALO3_SHADER_PACK`). A pack the launcher could not read or translate is reported, left out, and the game keeps drawing with the Xenos pack. To keep the Xenos shaders with the Performance pack installed, remove the file, or start the launcher with `HALO3_SHADER_PACK` naming `shaders/halo3_shaders.pack`: a pack named by the launch is kept. The launcher's choice is a launch option, so it wins over `[paths] shaders_pack` in `halo3.ini`. The game started without the launcher still selects the Xenos pack unless `HALO3_SHADER_PACK` or `[paths] shaders_pack` names another.

> **Notice:** the Performance pack is not included in this repository or in the app. It is made by the upstream project, [summers-aaron/halo-3](https://github.com/summers-aaron/halo-3), and comes with its releases: install your own copy. Without it the game draws with the shaders built from your disc.

The first run with the Performance pack compiles each pipeline in the background when a draw first needs it, so some objects appear late until then; the game lists every pipeline it makes in `~/Library/Caches/Halo3/metal3-pack-pipeline-keys.bin` and rebuilds them at the next start, before the match needs them. A pack may come with a seed list, a copy of such a file named after the pack with `.pipeline-keys` added (`shaders/halo3_shaders_performance.pack.pipeline-keys`): the game builds the pipelines its own list lacks the same way and adds them to that list, so a first run finds them made too.

### Off by default

The Performance pack is not part of the app, and the other settings here change speed or the image. These are off until you turn them on:

| Setting | Default | Turn it on with | What it changes |
|---|---|---|---|
| Performance pack | not installed: the Xenos pack built from your disc | your copy of the pack in `shaders/halo3_shaders_performance.pack` (see above); the app then uses it by itself | lighter shaders: the largest gain in frame rate |
| Relaxed shader math | `HALO3_METAL_MATH=safe` | `HALO3_METAL_MATH=relaxed` | Metal may reorder floating-point operations in shaders: faster, and a result can differ from `safe` in its last bits |
| Metal performance HUD | off | `MTL_HUD_ENABLED=1` | Apple's overlay with frame rate, frame time and GPU time |
| Frame rate cap | `0`, unlocked | **Start Menu > Settings > FPS Cap** (see above) | `30` shows every frame for exactly two refreshes of a 60 Hz panel |

`HALO3_METAL_MATH` and `MTL_HUD_ENABLED` are environment variables: the game reads them when the app starts from Terminal.

```sh
HALO3_METAL_MATH=relaxed MTL_HUD_ENABLED=1 "/Applications/Halo 3.app/Contents/MacOS/Halo3Launcher"
```

On a MacBook Air M1 at 2560x1600, a five-minute play session on Last Resort with the Performance pack and `HALO3_METAL_MATH=relaxed` averaged about 36 fps. That figure does not describe the defaults.

Common CLI flags (pass `--help` for all options):

| Flag | Description |
|---|---|
| `--iso PATH` / `--disc PATH` | Retail `.iso` or extracted disc directory (`HALO3_DISC`) |
| `--data PATH` | Saves, profiles, `dlc/`, and caches |
| `--res WxH` | Render resolution |
| `--window-mode MODE` | `windowed`, `borderless`, or `fullscreen` |
| `--fps N` | Frame rate cap: `0` unlocked (default), `30` locked, `60`, `120`, ... |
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

Metal shader archive from shader packs (the launcher does this itself at setup and at **Play**). `--pack` is repeatable: one archive then holds the modules of the Xenos pack (version 3, ABI 5) and of a Performance pack (version 2). Needs `spirv-cross` (`brew install spirv-cross`, or `--spirv-cross PATH`):

```bash
python3 port/tools/metal/shaders.py --pack halo3_shaders_xenos.pack \
  --pack halo3_shaders_performance.pack --msl-archive halo3_xenos.msl.pack
```

Tests of the shader tools, on synthetic packs (no game data):

```bash
python3 port/tools/metal/shaders_test.py               # shaders.py
python3 port/packaging/macos/launcher_shaders_test.py  # builds the launcher (build-launcher.sh) and runs its shader step
```

Each `port/tools/metal/*_test.sh` script compiles one renderer test with `clang++` (`CXX` overrides it) and runs it:

| Script | Arguments |
|---|---|
| `color_load_fuzz_test.sh`, `color_load_test.sh`, `pack_frontend_test.sh`, `pack_pipeline_test.sh`, `pack_vertex_test.sh`, `readback_test.sh` | none |
| `pack_fragment_test.sh` | optional: a directory of `.metal` modules to check |
| `pack_backend_test.sh` | a version 2 pack and an MSL archive (`shaders.py --msl-archive`) |
| `pack_math_image_test.sh` | none: checks the method on a synthetic pack. With `HALO3_MSL_ARCHIVE` and `HALO3_SHADER_PACK` set, and math modes as arguments, it reports how far each mode moves the pixels of every pixel module from `safe` (a measurement, not a test) |
| `vertex_fetch_test.sh` | a directory of `.metal` modules (the `msl3` folder of a `shaders.py --cache` directory) |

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
