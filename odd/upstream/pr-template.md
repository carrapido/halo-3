# PR <n>/6 — <title>

Part of #<issue>. Base: `<previous PR branch or master>`. Builds and runs on its own.

## What
<2–4 bullets: behaviour added for macOS>

## Why
<the problem on macOS, with the observed symptom or log line>

## Files
| Path | Change | Platforms affected |
|---|---|---|
| `...` | ... | macOS only / Metal only / all |

## Invariants (reviewer and agent checklist)
- [ ] Non-macOS behaviour unchanged: every hunk in a shared file is guarded (`__APPLE__`, Metal kind, or the macOS CMake block). List: <file:line ranges>
- [ ] Upstream names unchanged (no renames or deletions of other platforms' code)
- [ ] No game data added
- [ ] Builds on its own on top of its base

## Verification
| Check | Command | Result |
|---|---|---|
| macOS build | `ninja -C build-pc/macos halo3` | ✅ |
| Runtime | `HALO3_METAL_CAPTURE_FRAME=1100 …` (main menu) | ✅ / screenshot |
| Linux/Windows | container build (maintainer) | ⏳ |

## Not in this PR / known limits
<bullets>
