# PR 6/6 — feat(metal): native vertex fetch for the Xenos shaders

Part of #119. Base: the branch of #125. Draft: the hunks below are those of the fork and still have to be ported onto the #120-#125 chain, where the frontend is `vulkan_device.cpp`.

## What
- Vertex shaders read their streams through Metal `[[stage_in]]` attributes when every vertex of the draw is proven to be inside its streams.
- Any other draw with a known layout uses the same decode as before with its format, offset and stride fixed by function constants. The bounds checks stay.
- The generic shader keeps drawing until the specialized pipeline is ready, and for every shader the rewrite does not recognize.
- `HALO3_METAL_VERTEX_FETCH=generic|fixed|native` selects the highest path allowed (default `native`), to compare them on one binary.

## Why
The translated Xenos vertex shaders decode each vertex element at run time from its fetch constant: format, byte order, offset and bounds. On an M1 at 2560x1600 that cost keeps the GPU above the 33.3 ms of a 30 fps frame.

Last Resort, two interleaved rounds, warm pipeline cache:

| | Before | After |
|---|---|---|
| Average fps | 26.58 / 26.52 | 29.35 / 29.34 |
| 1% low fps | 17.20 / 18.18 | 20.83 / 21.30 |
| GPU median | 40.29 / 41.18 ms | 37.70 / 37.73 ms |
| Frames presented in 33.3 ms | 74 % / 73 % | 94 % / 95 % |

## Files
| Path | Change | Platforms affected |
|---|---|---|
| `port/sdk/d3d/metal_vertex_fetch.{h,mm}` | new: rewrite of the MSL, layouts, vertex range proof | Metal only |
| `port/sdk/d3d/metal_pipeline.mm`, `metal_bind.h` | specialized pipelines built in the background, saved layouts | Metal only |
| `port/sdk/d3d/metal_commands.mm` | path selection and vertex buffers per draw, counters | Metal only |
| `port/sdk/d3d/metal_resources.mm`, `metal_internal.h` | a serial that changes with a buffer's contents | Metal only |
| `port/sdk/d3d/gpu_backend.h` | one optional operation, last in the table | all (null elsewhere) |
| `port/sdk/d3d/gpu_device.cpp` | the draw hands its fetch layout and stream buffers to the backend | Metal only |
| `port/tools/metal/vertex_fetch_test.{mm,sh}` | new: bit-exact comparison of every path | macOS only |

## Invariants (reviewer and agent checklist)
- [ ] Non-macOS behaviour unchanged. `cmd_xenos_vertex_input` is last in `s_gpu_backend_ops`, so tables filled by position keep their order and leave it null, and the wrapper tests it. `g_xe_stream_views` equals `!g_xe_device_addresses` on every other backend. The call in `xenos_draw` tests for the Metal kind.
- [ ] Upstream names unchanged
- [ ] No game data added: the test takes a directory of converted modules made locally from the user's own disc
- [ ] Builds on its own on top of its base

## Verification
| Check | Command | Result |
|---|---|---|
| macOS build | `ninja -C <build> halo3` | passes on the fork |
| Outputs equal to the generic shader | `port/tools/metal/vertex_fetch_test.sh <modules>` | 134 modules, 1798 comparisons, 0 failures |
| Runtime | Last Resort, about 1400 native, 17 to 31 fixed and 0 generic draws a frame | passes on the fork |
| Linux/Windows | container build (maintainer) | pending |

## Not in this PR / known limits
- The comparison does not tell NaN payloads apart, nor denormals (below 1.2e-38) from zero: the generic decode flushes them.
- Measured on an M1 with macOS 27 only.
- Shaders that compute their own vertex index, such as decorators, use the fixed path. Tessellated water keeps the generic fetch.
- An index buffer written by the GPU would need to renew the buffer's content serial. None exists today.
