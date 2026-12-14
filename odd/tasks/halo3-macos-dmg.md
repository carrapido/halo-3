# Halo 3 macOS port → DMG
Port https://github.com/summers-aaron/halo-3 (clone: `halo-3/`) to macOS Apple Silicon and package it as a `.dmg`.
Game data comes from the user's own retail ISO: `~/Desktop/Halo3-ISO-dump/Halo 3 (World) (En,Ja,Fr,De,Es,It,Pt,Zh,Ko).iso` (never bundled in the DMG).

## Specs
- S1: "Checa el repo que te voy a pasar" — inspect https://github.com/summers-aaron/halo-3.
- S2: "Hazlo en Porta para Macoes" / "portealo a un dmg" — a playable macOS build delivered as a `.dmg`.
- S3: "Tengo la ISO de juego Dompeado de mi Xbox 360 en el escritorio" — use the ISO in `~/Desktop/Halo3-ISO-dump/` as the disc source.
- S4: "Puedes usar un Swarm para terminar Swarméalo todo lo que puedas Usa demasiados agentes" — parallelize with subagents wherever units are independent.
- S5: "Eh un plan de cómo podrías hacerlo" — a written plan (this document + `PLAN` section below).
- S7: "quiero que exclusivamente solo use la API de metal" — the macOS renderer is native Metal only: no Vulkan loader, no MoltenVK in the build or the DMG (user chose "Metal nativo puro (sin Vulkan ni MoltenVK)").
- S8: "Quita toda referencia que tenga que ver con Android, Windows, o todo lo que no sea OS X." / "Este repo simplemente es de OS X y nada más." — delete Android/Windows/Linux code, build branches, toolchains, packaging, docs; rename shared *_linux files used by macOS to *_macos and strip non-Apple branches; delete the Vulkan backend (after the Metal backend draws) and rename vulkan_device.cpp → gpu_device.cpp. Xbox 360 / XDK / MS-ABI internals the game itself needs (e.g. -D_WIN32, aarch64-pc-windows-msvc-macho objects) stay: they describe the guest, not a host platform.
- S9: "debe tener un redimeiento de  sesenta fps en en una macbook air m1 res nativa ese es tu requerimiento" — sustained 60 fps at native resolution (2560x1600 panel) on MacBook Air M1 (this dev machine: MacBookAir10,1, M1 7-core GPU, 8 GB). Acceptance: measured frame times in campaign and multiplayer maps, no shader-compile hitches after warm-up.
- S6: "También haz un enagrama Para que otro agente ... puedo usar el contexto ... el proyecto" — Engram memory entry so another agent can resume with full context.

## Plan
Environment (done, outside repo): `source /Users/crpd/halo-3-OSX/env.sh` puts Homebrew llvm@22, lld@22, `.venv` (Pillow, fontTools) and `build-tools/` (xiso, xex2pe, shaderpack built with Homebrew Odin) first on PATH. cmake/ninja/odin/inkscape installed.
Configure: `cmake -S port/build -B build-pc/macos -G Ninja --toolchain $PWD/port/build/toolchains/aarch64-apple-darwin.cmake -DCMAKE_C_COMPILER=$(which clang) -DCMAKE_CXX_COMPILER=$(which clang++) -DCMAKE_BUILD_TYPE=Release -DHALO3_RETAIL_PE=$PWD/local/reference/default.pe`; build `ninja -C build-pc/macos halo3 halo3_app`.
Disc (gitignored `halo-3/local/`): ISO extracted to `local/h3disc` (default.xex + 28 maps), `local/reference/default.pe` via xex2pe, Xenos SPIR-V pack → `local/packs/halo3_shaders_xenos.pack`; upstream v0.11.4 performance pack + pipeline keys → `local/upstream/`.

Architecture decisions:
- Renderer (S7): native **Metal only**. The existing metal_backend.mm is a presentation probe that refuses game draws; it must become a complete gpu_backend implementation. Shaders: Xenos SPIR-V pack → MSL (SPIRV-Cross) → metallib, built at first-run from the user's disc. No Vulkan/MoltenVK bundled. (Superseded: MoltenVK plan, see L3.)
- First-run: a native Cocoa launcher (`Contents/MacOS/Halo3Launcher`, the bundle's CFBundleExecutable) asks for the ISO / disc folder, runs bundled `xiso extract`, `xex2pe`, `shaderpack --xenos --xenos-abi 5 --all` into `~/Library/Application Support/Halo3/` (disc/, default.pe, shaders/halo3_shaders.pack, setup.ready), then execs `Contents/MacOS/halo3` with `HALO3_DISC`, `HALO3_RENDERER=metal`, `HALO3_RENDERER_FALLBACK=0`.
- DMG: `Halo 3.app` + `/Applications` symlink, UDZO via hdiutil, ad-hoc signed. No proprietary assets (disc, default.pe, Xenos pack) inside the DMG.

Interfaces between units:
- Launcher source `port/packaging/macos/launcher_macos.m`, built by `port/packaging/macos/build-launcher.sh <build-dir>` → `<build-dir>/Halo3Launcher`.
- `port/packaging/macos/package.sh <build-dir> [app]` bundles: halo3, Halo3Launcher, halo3.metallib, xiso/xex2pe/shaderpack tools (from `$HALO3_TOOLS_DIR`), Vulkan loader + MoltenVK + ICD (from Homebrew prefixes), optional performance pack + pipeline keys (`$HALO3_PERF_PACK_DIR`), icon. `port/packaging/macos/make-dmg.sh <app> <out.dmg>` builds the DMG.

## Tasks
- T1 [S1,S5] Exploration swarm (toolchain, GPU, disc/packaging, runtime) — explore ×4 — no commit — done
- T2 [S6] Engram project context `halo3-macos/project-context` — inline — no commit — done
- T3 [S2] Fix macOS compile errors so `halo3` links — inline — commit cceafab — done (Mach-O binary links, starts, reaches renderer selection)
- T4 [S2] ~~Vulkan on MoltenVK~~ — dropped by S7 (worker cancelled before any edit)
- T8 [S7] Native Metal backend = fill all 113 ops of s_gpu_backend_ops (port/sdk/d3d/gpu_backend.h:627-802); vulkan_device.cpp is API-neutral and stays. Metal runs ABI 5 Xenos packs only (ABI 6 is Vulkan-only), caps.shader_module_format = SPIR-V (pack check), modules resolved as `h3_module_<hash64>` in a metallib. Shared private header `port/sdk/d3d/metal_internal.h` (owned by T8a) defines the backend struct and resource structs every Metal file uses.
  - T8a core + resources: metal_internal.h, metal_backend.mm (create/caps/ops table/backend ops/frames), metal_resources.mm (buffers, images, views, samplers, 67-format map, render targets) — worker — commit (see git log) — done (builds; --metal-smoke 59.9 fps, gpu 0.75 ms; game stops at NULL xenos_layout → T8b)
  - T8b shaders + pipelines: metal_pipeline.mm — worker (after T8a) — commit
  - T8c bind groups + commands + occlusion: metal_commands.mm — worker (after T8a) — commit
  - T8d helper compute passes + presentation/blit: metal_present.mm — worker (after T8a) — commit
  - T8e frontend: gate Vulkan-only `caps.kind` paths and prewarm in vulkan_device.cpp, gpu_backend.cpp ordering/gather_depth for Metal — worker — commit db2a2a0 — done (ABI5-only pack on Metal, prewarm off, CPU rect-list expansion; tess water skipped, point lists need caps.point_sprites=1)
- T10 [S8] Inventory of every non-macOS file/branch/reference — explore — no commit
- T11 [S8] Remove non-macOS build system, toolchains, container, packaging, launchers, tools-only-for-other-OS, docs (README) — worker (after T8a releases CMakeLists.txt) — commit 2bee0cc — done (CMakeLists non-macOS branches moved to T12; leftover comments in launcher_macos.m, test_hooks_noop.cpp, stubgen main.odin)
- T12 [S8] Runtime/SDK: delete *_windows/*_android/*_linux not used by macOS; rename used *_linux → *_macos; strip non-Apple #if branches in port/ — worker — commit
- T13 [S8,S7] Delete Vulkan backend, rename vulkan_device.cpp → gpu_device.cpp — worker (after Metal draws) — commit
- T14 [S9] Performance: frame-time instrumentation (fps/frame-time overlay or log), measure on this MacBook Air M1 at 2560x1600 (first-boot default picked 3360x2100 — fix to the panel's native pixels), pipeline/MTLBinaryArchive warm cache built at setup, upload/argument-buffer reuse, profile with Metal System Trace; iterate until 60 fps — workers + verify — commits
- T9 [S7] Shader pipeline: Xenos SPIR-V pack → MSL (spirv-cross, + --msl-force-active-argument-buffer-resources) → metallib at first-run setup into the data dir, cached per module hash, ABI 5 check, rect-list/tess handling, launcher `runMetalShaderStep` hook — worker — commit
- T5 [S2,S3] Native macOS launcher + first-run setup from ISO — worker B — commit 2ed95c2 — done (headless --setup-only verified; GUI/ISO path pending T7)
- T6 [S2] Bundle packaging + DMG script + CMake `halo3_dmg` target + README macOS section — worker C — commit (see git log, after 2ed95c2) — done (dry run: bundle + DMG verified, no /opt/homebrew refs)
- T7 [S2,S3] End-to-end: build app, run with user's ISO, boot to main menu, produce `Halo3-macOS-arm64.dmg` — inline + verify — no commit

## Log
- L1 (user, verbatim): "Checa el repo que te voy a pasar Hazlo en Porta para Macoes Tengo la ISO de juego Dompeado de mi Xbox 360 en el escritorio llamado Halo 3-ISO guión Dump Puedes usar un Swarm para terminar Swarméalo todo lo que puedas Usa demasiados agentes No te limites en ello Eh un plan de cómo podrías hacerlo También haz un enagrama Para que otro agente Ot Otra ya puedo usar el contexto O en sí el proyecto Que estamos haciendo https://github.com/summers-aaron/halo-3 portealo a un dmg"
- L8 (user, verbatim): "debe tener un redimeiento de  sesenta fps en en una macbook air m1 res nativa ese es tu requerimiento". Evidence: host is MacBookAir10,1, Apple M1 (7-core GPU), 8 GB, display 2560x1600 Retina.
- L7 (user, verbatim): "Quita toda referencia que tenga que ver con Android, Windows, o todo lo que no sea OS X." Answers: Vulkan → "Sí, borrar Vulkan"; *_linux files → "Renombrar a *_macos y limpiar (Recomendado)". Then: "Este repo simplemente es de OS X y nada más."
- L6 (user, verbatim): "Haz un repo completamente diferente en mi cuenta de carrapido y ve subiéndolo y llámalo igual que el que la carpeta en la cual está. Que es Halo 3 os X." Visibility chosen: "Privado (Recomendado)". Done: private https://github.com/carrapido/halo-3-OSX (not a fork); remotes origin = carrapido/halo-3-OSX, upstream = summers-aaron/halo-3; master + feat/macos-dmg pushed; push after every work-unit commit. Verified 0 disc artifacts (local/, *.iso, default.pe, *.pack) in the pushed tree.
- L5 (decision): DMG users have no Xcode/Metal toolchain (`xcrun metal` fails without `xcodebuild -downloadComponent MetalToolchain`). Runtime shader path: first-run setup turns the SPIR-V pack into an MSL source archive with a bundled spirv-cross; the Metal backend compiles functions lazily with `newLibraryWithSource:` and caches pipelines in MTLBinaryArchive. Offline metallib (shaders.py + xcrun metal) stays a dev/CI option.
- L3 (user, verbatim): "También quiero que use exclusivamente, antes de que empieces a hacer el port, quiero que exclusivamente solo use la API de metal." Clarified via choice: "Metal nativo puro (sin Vulkan ni MoltenVK)".
- L4 (evidence): macOS objects failed (939 TUs) with `unknown type name '__vector4'`: case-insensitive APFS makes xdk-compat forwarders (VectorIntrinsics.h/PPCIntrinsics.h) resolve back into port/sdk/include wrappers behind set guards. Fix: drop port/sdk/xdk-compat/include/xbox from system includes on macOS (CMakeLists.txt). Xenos pack built from disc in 11 s: 2896 modules, 0 failed, ABI 5.
- L2 (evidence): repo cloned at fd01065 (v0.11.3). README already claims "macOS Apple Silicon cross-build support". macOS target exists in port/build/CMakeLists.txt:143,237,326,426 (Mach-O via LLVM pass plugin port/tools/macho, stage-1 link, `halo3_app` target → port/packaging/macos/package.sh). Metal backend port/sdk/d3d/metal_backend.mm is a 327-line presentation-probe subset vs ~35k-line Vulkan backend. Host: arm64, macOS 27.0.1, Apple clang 21; Homebrew has molten-vk, vulkan-loader, vulkan-headers; toolchain wants clang-22/llvm-config/llvm-ar.
