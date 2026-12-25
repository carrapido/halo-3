---
status: in-progress
---
# Metal native vertex fetch

Objective: cut the GPU vertex cost of the Metal backend with native vertex fetch, image unchanged. Branch `feat/metal-native-vertex-fetch` (local). Delivery: `ask-on-risk`; upstream route is a sixth PR stacked on summers-aaron/halo-3#125.
Test runner: `port/tools/metal/vertex_fetch_test.sh`. Game check: `local/bench/bench.sh` (Last Resort, 2560x1600).

## Specs
- S1 "Arranco con la versión N": a plain vertex shader draw whose vertices are provably inside their streams reads them through Metal `[[stage_in]]` attributes.
- S2 F is the fallback for what N cannot cover: the vertex layout (format, offset, stride, byte order) is fixed at pipeline creation through function constants and the bounds checks stay.
- S3 The generic shader keeps drawing until the specialized pipeline is ready; a draw is never skipped or stalled because of the specialization.
- S4 Vertex outputs are bit-identical to the generic shader for every module and layout (depth and color passes of one mesh may use different paths). NaN payloads and denormals (below 1.2e-38, flushed to zero by the generic decode's multiply) are not told apart.
- S5 A shader the transformation does not recognize stays generic.
- S6 `HALO3_METAL_VERTEX_FETCH=generic|fixed|native` selects the highest path allowed (default `native`), so before and after run on one binary.
- S7 Other platforms are unchanged: every hunk in a shared file is gated to the Metal backend.
- S8 "esto luego va a ser un pull request": reviewable as one PR on top of the open macOS chain.

Assumptions: attributes deliver raw 32-bit words and the shader keeps its own decode, so S4 does not depend on how a GPU family converts normalized formats. Instanced fetch for decorators is a separate decision, taken after measuring.

## Tasks
- [x] T1 [S2,S4,S5] MSL transformation and its bit-exact test over every pack vertex module (inline)
- [x] T2 [S1,S2,S3,S6] Backend: layouts, specialized pipelines, prewarm list, vertex buffer binding, counters (inline)
- [x] T3 [S1,S7] Frontend: hand the fetch layout, buffers and proven vertex range to the backend (inline)
- [x] T4 Benchmark harness and baseline (delegated: independent of the code)
- [x] T5 [S4] Game check: baseline vs fixed vs native, images and GPU times (inline)
- [x] T6 Independent verification (delegated: concurrency in the pipeline workers)
- [ ] T7 [S8] PR text and the port onto the macOS PR chain (inline)

## Log
- L1 2026-12-24 user: "Arranco con la versión N, Usa todos los agentes que quieras, ponte el loop, puedes testear, puedes compilar la ISO que de mi propio dump. Toma en cuenta que esto luego va a ser un pull request o no sé cuál sea la mejor forma de hacerle merge a esto con el repo original de la decomp, del decomp de Halo 3. https://github.com/summers-aaron/halo-3"
- L2 2026-12-24 user: "No te limites en agentes. Nada más distribuye bien las tareas. No fragmentes tanto el proyecto en agentes."
- L3 2026-12-24 synthetic benchmark before this work (M1, 119 vertex shaders, one format): fixed 0.45x, fixed without bounds checks 0.32x, native 0.27x of the generic vertex cost.
- L4 2026-12-24 the port already converts paged geometry to host byte order on load (`port_resource_swap_page`), so native fetch needs no converted copies.
- L5 2026-12-24 upstream `master` (fd01065) only carries a Metal presentation probe; PR #121 replaces it. #120-#123 and #125 are open and unmerged.
- L6 2026-12-24 T1 RED: 134 of 134 modules unrecognized. First GREEN attempt failed 127 of 1796 comparisons. Causes found: (1) elements without a format lost their declaration swizzle, which can ask for a constant 1; (2) the compiler evaluated `exp2`/`rsqrt`/`sqrt` of a constant component at compile time and rounded it differently from the GPU, fixed by reading only constant components from the uniform buffer. Ruled out by measurement: NaN inputs, and division by a constant (identical to division by a uniform for every 17-bit integer and all 11 denominators).
- L7 2026-12-24 T1 GREEN: 134 modules, 0 unrecognized, 1798 comparisons (726 native), 0 failures (`port/tools/metal/vertex_fetch_test.sh`).
- L8 2026-12-24 T2 and T3 written, not yet run in the game. The backend picks the specialized pipeline per draw only when it is ready (`metal_fixed_pipeline`); the frontend passes the proven end of the vertex range (`proven_vertex_end`, cached per index range and touch generation), 0 when unproven. Layouts persist in `metal3-vertex-layouts.bin`, pipeline keys move to version 2.
- L9 2026-12-24 T4 baseline (Last Resort, 2824x1600 drawable, two runs): GPU p50 41.71 and 40.69 ms, 26.32 and 26.30 fps.
- L10 2026-12-24 T4 done: harness in `local/bench` (git-ignored); treat GPU p50 changes under 3% as noise.
- L11 2026-12-24 Metal validation run (native): no vertex, buffer or pipeline error; only empty encoders and the screenshot's framebufferOnly copy.
- L12 2026-12-24 T5 measured, one binary, warm, two interleaved rounds, Last Resort. GPU p50 ms: generic 40.43 / 40.48, fixed 37.22 / 37.08, native 36.53 / 36.69. Average fps: 26.50 / 26.44, 28.81 / 29.01, 29.53 / 29.32. Frames shown for 33.3 ms: 73%, 92%, 95%. Per frame about 1400 draws native, 30 fixed, 0 generic. Native over fixed is 0.4 to 0.7 ms, inside the 3% noise mark. CPU record time stays at 33.2 ms p50 and is the next limit for a stable 30 fps.
- L13 2026-12-24 T6 independent verification of the first version. Confirmed and fixed: (1) a saved pipeline key whose module has no source, or whose layout no longer fits the module, crashed the prewarm (reproduced: segfault in the test before the fix); (2) the vertex range was cached apart from the index upload and could go stale; (3) lost or cut layout records were never repaired; (4) an overriding shader library was bypassed by the fixed pipelines; (5) generic mode paid for the range scan. No data race found.
- L14 2026-12-24 decision: the vertex range proof moved from `gpu_device.cpp` into the Metal backend. It scans the same index buffer the GPU reads and is cached by the buffer's content serial, so it cannot disagree with the draw. The shared file keeps 16 changed lines instead of 89.
- L15 2026-12-24 first build after the fixes: a cut `metal3-vertex-layouts.bin` and a deleted one both start cleanly and are rebuilt (16416 bytes). Empty-encoder warnings: generic 22 and native 24 with a cold cache, 0 with a warm one, so they do not come from this change.
- L16 2026-12-24 the final benchmark of the corrected build is void: the Mac was in use, the window lost focus and most runs never entered the match (230 to 850 draws instead of 1430). The validation and cut-layouts runs kept focus and stand; the deleted-layouts run only reached the menu. Repeated through `local/bench/when_idle.sh`, which waits for an idle Mac and discards unfocused runs.
- L17 2026-12-24 full bit-exact run on the corrected build: 134 modules, 0 unrecognized, 1798 comparisons (726 native), 0 failures. Final reread done, no logic change. Only the benchmark of this build is pending.
- L18 2026-12-24 independent review of the snapshot: no blocker. Fixed: (1) while every worker builds specialized pipelines, a generic one waited past its budget and its draws were skipped (a specialized build takes 94 ms on average, 327 ms at worst); an urgent job now gets one worker past the limit, which takes no prewarm. (2) A fetch with a computed or out of range element index threw on a worker thread and closed the game; the shader now stays generic (test seen failing first). (3) `needs_vertex_end` read a module's fields before its pipeline was published. Also named the register tracking conditions and shared one hash.
- L19 2026-12-24 accepted as is: the lookup of a dynamic stream misses on every refill (0.87 us each), and the layout file grows by about 16 KB a run with `HALO3_METAL_KEY_PREWARM=0`, a debug switch.
- L20 2026-12-24 exception to test first: the worker change has no runnable test outside the game; it is checked by build, reading and the deferred pipeline counts of a cold run.
- L21 2026-12-24 corrected build: links, and the full bit-exact run repeats 134 modules, 1798 comparisons (726 native), 0 failures. Its benchmark waits for an idle Mac.
- L22 2026-12-25 final benchmark of the corrected build, two interleaved rounds against 8aebdd8, every run focused and with a warm cache, Last Resort at 2560x1600 on an M1: average 26.58 and 26.52 fps before, 29.35 and 29.34 after; GPU p50 40.29 and 41.18 ms before, 37.70 and 37.73 after; frames presented in 33.3 ms 74 and 73 % before, 94 and 95 % after. About 1400 native, 17 to 31 fixed and 0 generic draws a frame. The GPU median is still above 33.3 ms, so 30 fps is close but not held.
- L23 2026-12-25 next: T7, the port onto the open macOS pull request chain. Nothing is pushed.
- L24 2026-12-25 native review (four lenses) of 8aebdd8..2faafcc: approved and acknowledged, nine advisory findings. Followed up: the bit-exact test compared a variant that was not drawn with zeros, so it could pass against an all-zero expected output; it now counts as a failure (seen failing with a pipeline broken on purpose). Full rerun: 134 modules, 1798 comparisons, 0 failures; in 43 layouts the generic output itself is all zeros.
- L25 2026-12-25 checked and not reachable today: the cached index range would go stale if the GPU wrote an index buffer. Every index buffer comes from `upload_indices`, written by the CPU; buffers written by the GPU are only bound as vertex streams or tessellation factors. A new writer must renew `content_serial`.
- L26 2026-12-25 open, minor: an unknown `HALO3_METAL_VERTEX_FETCH` value selects native without a message; the layout file shares the version of the key file.
- L27 2026-12-25 T7: PR text drafted in `odd/upstream/pr-native-vertex-fetch.md`. Checking its claims found that upstream's `vulkan_gpu.cpp` fills `s_gpu_backend_ops` by position, so the new operation moved from the middle of the table to its end, where a table that does not name it leaves it null. Pending: the port onto the #120-#125 chain (frontend in `vulkan_device.cpp`).
