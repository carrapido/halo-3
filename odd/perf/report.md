# T14a — Metal performance diagnosis (S9 60 fps, S10 stable fps, black gap before the menu)

Machine: MacBook Air M1 (7-core GPU, 8 GB), panel 2560x1600. Build `build-pc/macos-perf` (Release, b3cc659 + no edits).
Scene: main menu, `HALO3_RESOLUTION=2560x1600` (the `--res` flag is ignored; the env/ini setting is what applies).
Tools: HALO3_METAL_STATS, HALO3_METAL_LABELS + `xctrace record --template 'Metal System Trace'` (5 s and 32 s),
HALO3_METAL_CAPTURE_FRAME (in-game PPM captures only), scratch MSL archives in /tmp/h3perf (never in the repo).

**Measurement caveat.** From ~22:15 the GPU was shared: up to 4 other halo3 instances (other workers) rendered at
2560x1600 plus ninja builds, and swap reached 3.75/4 GB. The same menu then went from ~190 ms to 220-300 ms GPU.
Numbers marked (*) were taken under contention; A/B pairs inside one trace or one lockf-serialized batch are
comparable to each other. From 22:30 all timed runs use `lockf /tmp/h3-gpu.lock`.

## Benchmark (T14g): repeatable menu and gameplay runs

Why a HEAD run once "reached gameplay by frame ~1100": not attract mode and not an autostart. With no input the game
stays at the main menu (verified: focused run, frames 700-1300 all menu), whose background is a live 3D flyover of the
Ark (GPU 26-38 ms). A real level only loads after a button press, and the game ignores all input, scripted too, while
its window is unfocused (port/sdk/xam/xam.c zeroes the pad). The default user data (`~/Library/Application
Support/Halo3`) also has a campaign save, so the first menu item there is "Resume solo game": one A press goes straight
into Sierra 117. A fresh `HALO3_DATA` folder gives a fixed menu instead ("Start solo game" first). The T14f run most likely got
one such press (not recorded); its "gameplay" may also have been the menu's 3D background.

Repeatable gameplay: a fresh data folder plus a scripted pad (`HALO3_INPUT_SCRIPT`, ms after the first controller poll):
main menu -> Custom Games -> Start Game = a 1-player Slayer on **Last Resort** (the lobby default), in play from
~48 s (frame ~1450 at the 30 lock). The player stands at his spawn (spawns may differ between runs: compare
distributions, not single frames).

```bash
D=$(mktemp -d)                                  # fresh profile: fixed menus, no saved campaign
HALO3_DATA=$D HALO3_METAL_STATS=1 HALO3_METAL_STATS_FILE=/tmp/h3-game.csv \
HALO3_INPUT_SCRIPT="34000:down,35000:down,36000:down,37500:space,43000:space" \
  /Users/crpd/halo-3-OSX/h3run.sh build-pc/<dir>/halo3 150 /tmp/h3-game.log  # gameplay window: 55-145 s
# menu: the same without HALO3_INPUT_SCRIPT, 125 s; menu window: 30-120 s
# the 30 lock: add HALO3_FPS=30 (the default is unlocked, fps_cap 0)
```

The run is only valid while the screen is unlocked and awake and the game window is frontmost: keep the display on
(`caffeinate -du`) and bring the window forward after it opens (click it, or `osascript -e 'tell application "System
Events" to set frontmost of (first process whose unix id is <pid>) to true'`). The stats line then must not say
`window unfocused`, and the CSV's `presented` column must be 1 (0 = never shown: locked screen or hidden window;
no present intervals then). Window: frames whose elapsed time (sum of `cpu_ms`) falls in the window; histogram of
`present_interval_ms` in refresh buckets (16.7 / 33.3 / 50 ms), avg fps, 1% low (mean of the worst 1% frame times),
max, GPU ms p50/p90/p99/max.

Results (build-pc/macos-opt-g = 50a7197 + T14g, display clock on, 2560x1600 render):

| case | presents (33.3 / 16.7 / 50 ms) | avg fps | 1% low | max ms | GPU p50 / p99 / max ms | GPU > 33.3 ms |
|---|---|---|---|---|---|---|
| menu, 30 lock, screen unlocked (24 s) | 668 / 26 / 26 of 721 (92.7 % at 33.3) | 30.00 | 24.7 | 41.5 | 28.3 / 33.3 / 37.3 | 7 of 721 |
| menu, 30 lock, screen LOCKED (90 s) | not shown | 28.31 | 22.6 | 84.9 | 39.9 / 45.2 / 47.6 | 2122 of 2548 |
| menu, unlocked, screen LOCKED (90 s) | not shown | 27.77 | 21.4 | 48.8 | 43.3 / 52.1 / 55.4 | 2499 of 2499 |
| gameplay, 30 lock, screen LOCKED (90 s) | not shown | 25.38 | 21.3 | 56.2 | 42.0 / 45.0 / 50.9 | 2284 of 2284 |
| gameplay, unlocked, screen LOCKED (90 s) | not shown | 25.18 | 21.8 | 48.1 | 42.4 / 45.5 / 49.9 | 2266 of 2266 |

The display slept and locked the screen during T14g: the LOCKED rows ran with the window never shown and not fullscreen
(3360x1904 window pixels), and their GPU times are 10-15 ms higher than the same menu while it was shown. Rerun them
with the screen unlocked. Even so, gameplay is GPU-bound above 33.3 ms: the 30 lock needs more GPU headroom first (S10).
The 16.7 / 50 ms pairs at the menu follow GPU frames over 33.3 ms: the late frame is shown one refresh late and the next
one catches up a refresh early (afterMinimumDuration does not hold it back).

## Baseline (b3cc659, menu, 2560x1600)

| metric | value |
|---|---|
| fps / GPU per frame (stats) | 4.5-5.8 fps, GPU 184-223 ms, CPU record 8-200 ms (varies) |
| trace channels (5 s, 27 frames) | fragment 130.2 ms, vertex 68.5 ms, compute 27.3 ms per frame |
| passes / draws / dispatches | 52 passes, 465-2101 draws, 18-34 dispatches per frame |
| frame times (32 s, 169 presents) | avg 192 ms, p50 189, p99 225, max 227.5; 169/169 frames > 33 ms |
| compiler register-spill events | 10 739 in 5 s (almost every pipeline: 32 B; worst 1.25 KiB) |

Per pass kind (ms per frame, trace t2560a):

| pass (label = size, color MTLPixelFormat, depth) | frag | vert | passes/frame |
|---|---|---|---|
| 2560x400 c110(RGBA16Unorm) d260(D32F_S8) — predicated tiles | 50.8 | 60.3 | 12 |
| 2560x1600 c110 d260 — main menu scene | 32.7 (one draw list: 36 ms) | 0.4 | 1 |
| 2560x1600 c110 d0 | 15.0 | 0.1 | 1 |
| 640x400 c110 d260 | 5.3 | 0.2 | 12.5 |
| 2560x1600 c115(RGBA16Float) d0 / d260 | 5.6 / 5.0 | ~0 | 1 / 1 |
| 1024x1024 c0 d260 (shadow) | 0.6 | 2.2 | 4 |
| compute (memexport/helpers) + blits | — | — | ~27 ms total |
| present (3360x2100 drawable) | 0.8 | — | 1 |

Top single encoders = the main 2560x1600 c110 d260 pass (33-37 ms each, every frame); draws
`[8cbf/03f001143f5a9623 x478]`, `[3d12/4ab9fce45d7f01a2]`, `[3d12/8dd9be3621962961]` x3, `[d962/75c8b4be1144dbbc]`,
followed by the 12 tile passes (6.2-6.8 ms each, vertex-dominated: `[be63/b386475b2db8cf58 n2664 ...]`).

## Ranked causes

### 1. SPIRV-Cross `[[clang::optnone]]` arithmetic helpers in every shader — ~65-70 % of GPU time
Evidence: 2870/2870 MSL modules define `[[clang::optnone]] spvFMul / spvFAdd / spvFSub / spvFMul{Vector,Matrix}*`
(emitted for SPIR-V `NoContraction`); a typical fragment shader calls them ~120-190 times (hot1 `8dd9be36…`: 190,
hot3 `4ab9fce4…`: 162). optnone keeps them out-of-line: real GPU calls with stack frames → the 32-byte spill reported
for almost every pipeline, no scheduling/vectorizing across them.
A/B (same build, scratch archive with optnone removed, fma bodies kept; same trace setup):

| | baseline | optnone removed | 
|---|---|---|
| main 2560x1600 pass (same draw list) | 33-37 ms | 6.6 ms |
| 12 tile passes frag / vert | 50.8 / 60.3 ms | 8.8 / 17.7 ms |
| channels frag / vert / compute per frame | 130 / 68 / 27 | 31 / 19.5 / 22.5 |
| GPU ms per frame (stats) | 184-223 | 58-70 |
| spill events in 5 s | 10 739 | 2 617 |

Parent's v2 archive (`shaders.py`: optnone → inline) under lockf: old 154-297 ms GPU / 3-7 fps vs v2 52-107 ms /
9-22 fps (*). Variant "plain" (`l*r`, `l+r`) is no faster than "inline" at the pass level within noise.
Visual A/B (frame 600 = Bungie intro, deterministic: old vs old again = 0 px differ):
- old vs v2 (warm): max 29/255, mean 0.19, 6.44 % px differ, 0.30 % > 8 levels, all on the logo's edges/gradients
  (subpixel/rounding pattern). Visually indistinguishable side by side; not bit-identical.
- old vs v2 cold run: max 198, 7.8 % px — a timing artifact (cold compile shifted which video frame was frame 600).
- The residual is deterministic (v2 warm run vs a second v2-derived warm run: 0 px differ). Hypothesis tested:
  FMA contraction once inlined. v3 = v2 + `#pragma METAL fp contract(off)` gave output identical to v2 (0 px), still
  max 29 vs old → contraction is not the cause (or the pragma has no effect). Unresolved: likely a rounding/denormal
  difference at the former call boundaries. Judge: imperceptible (edges only, 0.3 % px > 8 levels).
- Frame 1100 (menu) cannot be compared pixelwise: the menu animates on wall-clock time (old vs old: 94 % px differ);
  side-by-side frames show the same menu, UI and lighting with no artifacts.
Fix (done by parent in port/tools/metal/shaders.py): optnone → inline; if bit-exactness matters, add the contract(off)
pragma or keep `precise::`/`fma` explicit. Expected: menu GPU ~190 → ~60 ms.

### 2. UI-shell predicated tiling replayed 4x at full resolution — ~26 ms after fix 1 (111 ms before)
`rasterizer_xenon_main.cpp:1043` forces `g_tiling_configuration = 2` in the UI shell (4 tiles of 1152x160, scaled to
2560x400); `null_device.cpp` records the bracket and replays it per tile → 3 brackets x 4 tiles = 12 render passes,
each re-running all vertex work (vertex 60 → 17.7 ms after fix 1 is 4x the needed work) and loading/storing color +
depth. EDRAM tiling has no purpose on Metal (no 10 MB EDRAM limit).
Fix: frontend `source/rasterizer/rasterizer_render_targets.cpp` (`rasterizer_render_targets_update_tiling_settings`)
or `rasterizer_xenon_main.cpp`: on the port, give every configuration one full-frame tile so `BeginTiling(Count=1)`
takes the existing `direct_single_tile` path (`null_device.cpp:4280`); keep c108 (`p_tiling_vpos_offset`) = 0.
Expected: vertex −13 ms, fragment −2-4 ms (fewer pass loads/stores), 9 fewer passes → ~45 ms GPU.

### 3. Compute/blit work every frame — ~22-27 ms
~30-50 compute encoders + ~10 blit encoders per frame (`Compute Command 0` alone 3-8 ms; memexport particle rows,
EDRAM 7e3/resolve helpers, copies). Each is its own encoder with a fence wait (`fence_pending` on every dispatch and
blit in metal_commands.mm), so they serialize with the render passes.
Fix: metal_commands.mm — batch consecutive dispatches into one encoder, `updateFence` only when a later render
encoder reads the buffer, move resolves (`cmd_copy_image` same-format) into render pass store actions /
`storeAndMultisampleResolve`-style tile copies; metal_present.mm helpers on the same encoder. Needs a per-dispatch
GPU-time breakdown (counters below) to rank. Expected −8-15 ms.

### 4. Render-pass load/store traffic — est. 8-14 ms
52 passes/frame (44 at 1280x800), every color and depth attachment `storeAction = Store`, depth `Load` unless
cleared (metal_commands.mm `op_cmd_begin_rendering`). Color is RGBA16Unorm (8 B/px, the 7e3 emulation) and depth is
Depth32Float_Stencil8 (D24S8 absent on Apple), so one full-res pass with load+store moves ~130 MB; ~7 full-frame
equivalents per frame (4 full + 12 quarter tiles) ≈ 0.9 GB/frame ≈ 13 ms at ~68 GB/s. Also every sampled/depth image
gets `MTLTextureUsagePixelFormatView` (metal_resources.mm `image_create`), which can disable lossless compression on
Apple GPUs (hypothesis, not measured).
Fix (metal_commands.mm, frontend gpu_device.cpp): Store→DontCare for depth after its last use in a frame (scene depth
is resolved/copied explicitly), `k_gpu_discard_color` from the frontend when a resolve consumed EDRAM, merge
consecutive begin_rendering with identical attachments, memoryless depth for UI-only passes; PixelFormatView only for
images that actually get a non-identity view. Expected −5-10 ms.

### 5. CPU frame recording — 4-200 ms, the co-bottleneck once the GPU is fixed
Stats: record 8-200 ms (baseline), 18-74 ms with v2 (*). `sample` of the game thread at the v2 menu (10 s, 4611
samples, 16-22 fps): 61 % blocked in `-[CAMetalLayer nextDrawable]` (D3DDevice_Swap → port_vk_present →
`op_swapchain_acquire`), 23 % in `main_time_throttle` (the game's own frame throttle), 3 % in `metal_wait_slot`
(frame_begin), only ~8 % real work (port_vk_draw, EndTiling replay, `op_cmd_draw_indexed`, AGX encode).
So "record" is GPU back-pressure (drawable starvation: 3 drawables of 3360x2100, compositor downscale) counted as
CPU, not encoding cost; the CPU is not a bottleneck today. Fix (metal_backend.mm / metal_present.mm): acquire the
drawable only for the final present blit, measure the wait as "drawable wait" not "record", native-size drawable;
consider `maximumDrawableCount` 3 with 2 frames in flight to cut latency once GPU < 16 ms.

### Other findings (smaller)
- Pixel scaling (before fix 1, early, less contended): 1280x800 GPU 76-125 ms vs 2560x1600 184-223 ms: 4x pixels
  cost only ~2x → ~half the frame was resolution-independent (tile vertex replays, compute). 1920x1200 runs were
  contended (*) and are not usable.
- Present: drawable is 3360x2100 (window pixels of the scaled "looks like 1680x1050" mode) for a 2560x1600 render;
  the compositor then downsamples to the panel: an extra 27 MB/frame upscale + downscale (present pass 0.8 ms GPU
  plus compositor). Fix (T14 display-mode item): native 2560x1600 drawable / 1:1 layer contentsScale.
- metal_present.mm allocates and frees an `X32_Stencil8` texture view every frame (resource trace) — harmless for
  speed but the known debug-layer use-after-retire.
- Textures (code audit, not instrumented): mips are created from the Xenos fetch levels and sampled with hardware
  LOD (`max_lod` 1000, mip filter from the fetch); BC1-5 stay compressed; only r32g32b32 is expanded to RGBA32. No
  4k-unmipped pathology found. Shaders sample with implicit derivatives.
- Hot shaders (hot1-3): no doubles, no thread-memory array copies, loops are the Xenos light loop with
  `c[clamp(aL+k)]` constant-buffer indexing (fine); one `discard_fragment` behind the alpha-test function constant;
  ~10 `as_type`/`extract_bits` for vPos/fetch-constant decode — fine once inlined.
- Fast-math metallib A/B (HALO3_METAL_LIBRARY): run was contended and did not reach a stable menu window (*);
  not measured. It is secondary: the dev metallib was built from the same optnone sources.

## S10 — frame pacing / hitches
Menu frame times (baseline, 32 s): avg 192 ms, 1 % low 4.4 fps, max 227.5 ms, 100 % of frames > 20 ms and > 33 ms.
With optnone removed (*, contended 32 s): avg 108 ms, p50 84 ms, max 231 ms; stats windows 9-22 fps.
Hitch classes and evidence:
1. **MSL library compile on first use, on the render thread.** Cold (OS shader cache miss): 110-112 modules,
   7.06 s total, 30-357 ms each (log `compiled … from MSL in … ms`). Warm: 0.3-0.8 ms each. The OS cache is not
   reliable (a cold pass happened again after other archives were used).
2. **Render pipeline creation on first use.** Cold: 25 pipelines > 30 ms totalling 3.6 s (up to 1.17 s one
   pipeline); ~100 pipelines per menu. The MTLBinaryArchive never persists: `serializing the pipeline archive …
   Failed to generate machO … expecting 'fragment' stage in pipeline no. '73'` every run → no warm pipeline cache.
3. **Frame pacing logic.** fps_cap 60 + vsync auto = vsync off above 30 (gpu_device.cpp `swapchain_fifo`):
   frames are paced by a software timer and presented immediately → tearing and uneven intervals when below 60.
4. Texture uploads: 0-1.8 MB staging per frame at the menu, not a hitch source here.
5. Drawable wait: `nextDrawable` blocks 61 % of the game thread when the GPU is behind (cause 5); it hides inside the
   "record" stat, so record spikes (to 200 ms) are GPU-side, not CPU recording spikes.
Fixes: (a) build a real pipeline cache at setup: fix the archive (pipeline 73 is a vertex-only / rasterization-off
descriptor added to the archive — skip those or add with `fragmentFunction` nil handled), then prewarm all menu +
map pipelines into it (metal_pipeline.mm); (b) compile MSL → metallib at setup (launcher, T9 step) so runtime never
calls `newLibraryWithSource`; (c) async compile with a skip-draw fallback for anything still missing; (d) pace with
`CAMetalDisplayLink` (macOS 14) or `presentDrawable:afterMinimumDuration:` at 1/60 s with vsync on, and drop to a
stable 30 when the frame can't make 60.
Gameplay frame times were not measured (no auto-start; a `HALO3_INPUT_SCRIPT="45000:up,47000:space,50000:space"`
"Resume solo game" route exists in keyboard_mouse.c but was not run within the GPU-lock budget).

## Black screen before the menu (user question)
Timeline (warm shader cache, 2560x1600, captures + timestamps from launch):
- first present ~1.1 s (swapchain up 1.10 s; frame 120 at 4.5-5.4 s); intro video runs at the 30 fps cap.
- end of the Bungie/intro video ≈ 26.0 s (frame 750); frames 760-780 (26.3-26.9 s) are presented and black
  (mean luma 2/255) — frames keep flowing, the render thread is not blocked.
- first menu frame: frame 790 at ≈ 28.3 s (780→790 took 1.4 s: first menu frames build ~65-100 pipelines).
  Warm black gap ≈ 1.5-2.3 s.
Cold shader cache (first launch / after cache eviction): the 7.06 s of MSL compiles + ≥3.6 s of pipeline builds run on
the render thread while mainmenu loads (7.7-19.4 s in the log): frames 120→240 took 16.8 s, i.e. the screen holds a
black/frozen frame for ~10-12 s. That is the black box users see.
Map I/O, tag conversion and texture untile/upload were not separately instrumented; they are inside the 1.5 s warm gap.
On Xbox 360 the shell loads mainmenu.map behind the intro and shows only a brief fade to black; the extra seconds on
Mac are shader/pipeline compilation. Fixes: the S10 (a)+(b) items remove ~10 s cold and ~1 s warm; keep presenting the
last video frame (or a loading fade) instead of black while pipelines build. Expected gap: ≤ 0.5 s.

## Expected fps after each fix (menu, 2560x1600, GPU-bound estimates)
| step | GPU ms | fps |
|---|---|---|
| baseline | ~190 | ~5 |
| 1. optnone → inline (done in v2) | ~60-65 | ~15-17 |
| 2. one full-frame tile in the UI shell | ~45 | ~22 |
| 3. compute/blit batching | ~33 | ~30 |
| 4. DontCare / merged passes / compression | ~25 | ~40 |
| + native 2560x1600 drawable, CPU record wait fixed | ~20 | ~50 |
Reaching 60 (16.6 ms) needs a further per-draw pass on the main scene shaders (7e3 RGBA16Unorm → 32-bit target where
precision allows, half precision where the Xenos math allows) — to be measured with GPU counters after fixes 1-4.

## Reproduce
Scratch tools in /tmp/h3perf: `run.sh` / `run_ts.sh` (timestamped log), `trace.sh` (5 s trace + exports),
`rank.py` (per-pass ranking from exports), `ftstats.py` (present intervals), `rewrite.py` (MSL archive transforms),
`pdiff.py` (capture diff), `mslx.py` (MSL by hash).
