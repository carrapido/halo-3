#!/usr/bin/env python3
"""Translate SPIR-V shader packs (H3SP) to Metal Shading Language and, optionally, a metallib.

--pack takes the Xenos pack (version 3, ABI 5) or the pack built by DXC (version 2, port/shaders/shader_pack.h) and is
repeatable: one archive then holds every module of every pack, a module hash once, with the source CRC of the first
pack. --module needs a single --pack.

Outputs (pick one):
  --msl-archive FILE   H3MS archive of per-module MSL source (what first-run setup produces; the game compiles
                       functions lazily with -[MTLDevice newLibraryWithSource:]). The macOS launcher writes the
                       same format natively (port/packaging/macos/launcher_macos.m); keep both in sync.
  --output FILE        offline metallib (developer/CI path; needs the Xcode Metal toolchain: xcrun metal).
  --msl-only DIR       loose <function>.metal files for inspection.
Every module function is named h3_module_<16 hex digits> = (hash_hi << 32 | hash_lo) of its pack record, which is
what port/sdk/d3d/metal_*.mm look up.

Runtime binding model (spirv-cross --msl-argument-buffers, tier 1; checked against the generated MSL):
  * Descriptor set 0 (6 uniform buffers, SPIR-V bindings 0-5: XeSystem 0, XeFloatVS 1 / XeFloatPS 2, XeBoolLoop 3,
    XeFetch 4, XeVertexFetch 5) -> argument buffer at [[buffer(0)]]:
        struct spvDescriptorSetBuffer0 { constant XeSystem* m_48 [[id(0)]]; ... constant XeVertexFetch* m_54 [[id(5)]]; };
  * Descriptor set 1 (textures at bindings 0-127, samplers at 128-319) -> argument buffer at [[buffer(1)]]:
        struct spvDescriptorSetBuffer1 { texture2d<float> tf0_2d [[id(0)]]; ... sampler ... [[id(128)]]; };
    --msl-decoration-binding makes [[id(n)]] equal the SPIR-V binding; --msl-force-active-argument-buffer-
    resources keeps every resource the module declares (used or not). A module omits bindings it never
    declares (e.g. id(2) in vertex shaders), so struct layouts differ between modules: encode with the
    function's -newArgumentEncoderWithBufferIndex: (or argument-descriptor layout) using index = SPIR-V binding.
  * Vertex shaders have no [[stage_in]]: `vertex h3_module_X_out h3_module_X(constant spvDescriptorSetBuffer0&
    [[buffer(0)]], [constant spvDescriptorSetBuffer1& [[buffer(1)]],] uint gl_VertexIndex [[vertex_id]])`;
    fetch reads XeVertexFetch.stream[i] (uint2 = 64-bit address). Fragment inputs are `[[user(locnN)]]`
    matching the vertex outputs; compute (memexport) modules are `kernel` with [[thread_position_in_grid]].
  * SPIR-V PhysicalStorageBuffer pointers (vertex fetch, memexport via XeSystem.memexport[].zw) become
        *(reinterpret_cast<const device uint4*>(as_type<ulong>(uint2(lo, hi))))
    i.e. raw GPU virtual addresses: the backend writes MTLBuffer.gpuAddress (+offset) into those uniforms and
    must make the buffers resident (useResource:usage:stages: or a residency set) for each draw/dispatch.
  * Specialization constant 0 -> `constant bool alpha_test_enable_tmp [[function_constant(0)]];` defaulting to
    false when undefined: newFunctionWithName: works; pass MTLFunctionConstantValues (index 0, MTLDataTypeBool)
    to enable alpha test.
  * Vertex `gl_Position [[position, invariant]]`: compile with MTLCompileOptions.preserveInvariance = YES
    (offline: -fpreserve-invariance) or invariance is silently dropped.
  * Tessellation-evaluation modules (Halo 3's water; archive stage 2) become post-tessellation vertex functions:
        [[ patch(triangle, 0) ]] vertex h3_module_X_out h3_module_X(..., float3 gl_TessCoord [[position_in_patch]],
                                                                   uint gl_PrimitiveID [[patch_id]])
    drawn with drawPatches after the backend's factor kernel (port/sdk/d3d/metal_commands.mm draw_patches).
  * Geometry (rect-list expansion) and tessellation-control modules are not translated: Metal has no such stage
    (the backend's factor kernel does the tessellation helpers' work).

Version 2 modules follow the same rules with their own resources: argument buffers at [[buffer(0)]] (set 0: vertex or
compute) and [[buffer(1)]] (set 1: pixel) with [[id(n)]] = pack binding, and vertex inputs as [[stage_in]] attributes.
Vertex stream s is [[buffer(2 + s)]], so a vertex or tessellation-evaluation module that uses buffer 2 to 17 for
anything else is left out of every output and listed in the failures report as a translate failure, as the launcher
does. DXC does not mark positions invariant, so their vertex functions' [[position]] becomes [[position, invariant]]:
passes that draw the same geometry with different modules must agree on its depth.
"""
import argparse
from collections import namedtuple
from concurrent.futures import ThreadPoolExecutor, as_completed
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import zlib

D3D = Path(__file__).resolve().parents[2] / "sdk" / "d3d"
STAGES = {0: "vert", 1: "tesc", 2: "tese", 3: "geom", 4: "frag", 5: "comp"}
SKIPPED_STAGES = {"geom": "geometry (rect-list)", "tesc": "tessellation control"}
XENOS_ABI = 5
PACK_MAGIC = 0x50533348
PackLayout = namedtuple("PackLayout",
                        "header_words xenos_abi_word module_count_word module_offset_word blob_size_word "
                        "blob_offset_word table_crc_word is_performance")
PACK_LAYOUTS = {
    2: PackLayout(header_words=24, xenos_abi_word=None, module_count_word=4, module_offset_word=5, blob_size_word=12,
                  blob_offset_word=13, table_crc_word=15, is_performance=True),
    3: PackLayout(header_words=22, xenos_abi_word=4, module_count_word=5, module_offset_word=6, blob_size_word=19,
                  blob_offset_word=20, table_crc_word=21, is_performance=False),
}
VERTEX_FUNCTION_STAGES = ("vert", "tese")
VERTEX_STREAM_BUFFERS = range(2, 18)
HELPERS = ("depth_gather", "depth_pack", "display_gamma", "edram_7e3", "edram_decode_7e3",
           "pwl_convert", "resolve_downscale", "resolve_scale")
# Keep identical to kSpirvCrossFlags in port/packaging/macos/launcher_macos.m.
SPIRV_CROSS_FLAGS = ("--msl", "--msl-version", "30000", "--msl-argument-buffers", "--msl-argument-buffer-tier", "1",
                     "--msl-decoration-binding", "--msl-force-active-argument-buffer-resources")
METAL_FLAGS = ("-std=metal3.0", "-mmacosx-version-min=13.0", "-fpreserve-invariance")
CACHE_TAG = "msl3"  # bump when flags or post-processing change
# Archive content revision (header reserved[0]): 3 = the tessellation-evaluation modules are included. The launcher
# re-translates an older archive before launching (launcher_macos.m kMslArchiveRevision).
MSL_CONTENT_REVISION = 3

# H3MS archive (little endian). Mirrors the comment in port/packaging/macos/launcher_macos.m.
MSL_MAGIC, MSL_VERSION, MSL_HEADER, MSL_ENTRY = 0x534D3348, 1, 64, 32


def modules(path, selection):
    data = path.read_bytes()
    layout, h = pack_header(data)
    if layout.xenos_abi_word is not None and h[layout.xenos_abi_word] != XENOS_ABI:
        raise ValueError(f"Xenos ABI {h[layout.xenos_abi_word]} is not supported by Metal "
                         f"(need ABI {XENOS_ABI}: shaderpack --xenos-abi 5)")
    header, length = h[2], h[3]
    count, table, blob = h[layout.module_count_word], h[layout.module_offset_word], h[layout.blob_offset_word]
    if length != len(data) or not (layout.header_words * 4 <= header <= table <= table + count * 24 <= blob <= length):
        raise ValueError("invalid pack offsets")
    if (h[layout.blob_size_word] != length - blob
            or zlib.crc32(memoryview(data)[header:blob]) != h[layout.table_crc_word]):
        raise ValueError("invalid pack table CRC or blob length")
    for i in range(count) if selection is None else dict.fromkeys(selection):
        if not 0 <= i < count:
            raise ValueError(f"module {i} outside 0..{count - 1}")
        start, compressed, size, crc, lo, hi = struct.unpack_from("<6I", data, table + i * 24)
        if start + compressed > length - blob:
            raise ValueError(f"module {i} exceeds pack")
        spv = zlib.decompress(data[blob + start:blob + start + compressed])
        if len(spv) != size or zlib.crc32(spv) != crc or spv[:4] != b'\x03\x02\x23\x07':
            raise ValueError(f"invalid SPIR-V module {i}")
        yield i, (hi << 32) | lo, spv, layout.is_performance


def pack_header(data):
    magic, version = struct.unpack_from("<2I", data)
    if magic != PACK_MAGIC:
        raise ValueError("expected an H3SP SPIR-V shader pack")
    layout = PACK_LAYOUTS.get(version)
    if not layout:
        raise ValueError(f"unsupported H3SP pack version {version} (need a SPIR-V pack of version 2 or 3)")
    return layout, struct.unpack_from(f"<{layout.header_words}I", data)


def entry_point(spv):
    words = memoryview(spv).cast("B")
    offset = 20
    while offset + 4 <= len(words):
        word, = struct.unpack_from("<I", words, offset)
        end = offset + (word >> 16) * 4
        if not offset < end <= len(words):
            break
        if word & 0xffff == 15:  # OpEntryPoint
            model, = struct.unpack_from("<I", words, offset + 4)
            name = bytes(words[offset + 12:end]).split(b'\0', 1)[0].decode()
            return STAGES[model], name
        offset = end
    raise ValueError("SPIR-V has no supported entry point")


def postprocess(msl, adds_invariance):
    """Text fix-ups applied to spirv-cross output (keep in sync with the launcher).

    SPIRV-Cross emits its NoContraction helpers (spvFMul/spvFAdd/spvFSub, ...) as [[clang::optnone]] functions so the
    compiler cannot fuse them. optnone also forces a real call and register spills for every multiply/add, which made
    the Xenos fragment shaders ~5x slower on Apple GPUs. The helpers already spell the exact operation (fma(l, r, 0),
    etc.), which the compiler may not contract or fold without fast math, so plain inline keeps the same results.
    """
    inlined = msl.replace("[[clang::optnone]]", "inline")
    return with_invariant_position(inlined) if adds_invariance else inlined


def with_invariant_position(msl):
    return msl.replace("[[position]]", "[[position, invariant]]")


def tail(text, lines=6):
    return "\n".join(line for line in text.strip().splitlines() if line.strip())[-2000:].splitlines()[-lines:]


class Job:
    def __init__(self, index, key, stage, name, spv, pack=None, is_performance=False):
        self.index, self.key, self.stage, self.name, self.spv, self.pack = index, key, stage, name, spv, pack
        self.is_performance_vertex_function = is_performance and stage in VERTEX_FUNCTION_STAGES

    def location(self):
        return f"{self.index} ({self.pack})" if self.pack else str(self.index)


def pack_jobs(packs, selection):
    jobs, skipped, seen = [], {}, set()
    for path in packs:
        pack = path.name if len(packs) > 1 else None
        for index, key, stage, spv, is_performance in staged_modules(path, selection):
            if stage in SKIPPED_STAGES:
                skipped.setdefault((stage, pack), []).append(index)
            elif key not in seen:
                seen.add(key)
                jobs.append(Job(index, key, stage, f"h3_module_{key:016x}", spv, pack, is_performance))
    return jobs, skipped


def staged_modules(path, selection):
    try:
        for index, key, spv, is_performance in modules(path, selection):
            stage, _ = entry_point(spv)
            yield index, key, stage, spv, is_performance
    except (ValueError, struct.error, zlib.error) as error:
        raise ValueError(f"{path.name}: {error}") from error


def table_crc(path):
    layout, h = pack_header(path.read_bytes())
    return h[layout.table_crc_word]


def translate(args, job, work):
    """spirv-cross one module (cached by hash). Returns (msl path, error lines)."""
    cached = args.cache / f"{job.name}.metal" if args.cache else None
    if cached and cached.is_file():
        return cached, None
    spv = work / f"{job.name}.spv"
    raw = work / f"{job.name}.raw.metal"
    spv.write_bytes(job.spv)
    stage, original = entry_point(job.spv)
    r = subprocess.run([args.spirv_cross, str(spv), *SPIRV_CROSS_FLAGS, "--rename-entry-point", original, job.name,
                        stage, "--output", str(raw)], capture_output=True, text=True)
    spv.unlink()
    if r.returncode != 0 or not raw.is_file():
        return None, ["spirv-cross: " + line for line in tail(r.stderr + r.stdout) or [f"exit {r.returncode}"]]
    out = (cached or work / f"{job.name}.metal")
    tmp = out.with_suffix(".tmp")
    tmp.write_text(postprocess(raw.read_text(), job.is_performance_vertex_function))
    raw.unlink()
    os.replace(tmp, out)
    return out, None


def compile_air(args, src, work):
    obj = (args.cache or work) / (src.stem + ".air")
    if obj.is_file() and obj.stat().st_mtime >= src.stat().st_mtime:
        return obj, None
    tmp = work / (src.stem + ".air.tmp")
    r = subprocess.run(["xcrun", "-sdk", "macosx", "metal", *METAL_FLAGS, "-c", str(src), "-o", str(tmp)],
                       capture_output=True, text=True)
    if r.returncode != 0:
        errors = [line for line in (r.stderr + r.stdout).splitlines() if "error:" in line] or tail(r.stderr)
        return None, ["metal: " + line.replace(str(src.parent) + "/", "") for line in errors[:6]]
    os.replace(tmp, obj)
    return obj, None


def translate_and_check(args, job, work):
    path, error = translate(args, job, work)
    return path, error or vertex_stream_buffer_error(job, path)


def vertex_stream_buffer_error(job, source):
    if not job.is_performance_vertex_function:
        return None
    taken = [buffer for buffer in bound_buffers(source.read_text()) if buffer in VERTEX_STREAM_BUFFERS]
    if not taken:
        return None
    return [f"uses [[buffer({taken[0]})]]: buffers {VERTEX_STREAM_BUFFERS[0]} to {VERTEX_STREAM_BUFFERS[-1]} belong "
            "to the vertex streams"]


def bound_buffers(msl):
    return [int(buffer) for buffer in re.findall(r"\[\[buffer\((\d+)\)", msl)]


def write_archive(path, entries, source_crc):
    """entries: list of (key, stage_model, msl_text). Sorted by key for binary search."""
    entries = sorted(entries)
    table, blob = bytearray(), bytearray()
    for key, model, text in entries:
        raw = text.encode()
        packed = zlib.compress(raw, 6)
        table += struct.pack("<QIIIIII", key, len(blob), len(packed), len(raw), zlib.crc32(raw), model, 0)
        blob += packed
    blob_offset = MSL_HEADER + len(table)
    size = blob_offset + len(blob)
    head = struct.pack("<IIIIIIIIQIIIIII", MSL_MAGIC, MSL_VERSION, MSL_HEADER, len(entries), MSL_HEADER, MSL_ENTRY,
                       blob_offset, XENOS_ABI, size, source_crc, zlib.crc32(table), 30000, MSL_CONTENT_REVISION, 0, 0)
    assert len(head) == MSL_HEADER
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_bytes(head + table + blob)
    os.replace(tmp, path)


def build(args, work):
    started = time.monotonic()
    failures, jobs = [], []
    sources = []  # (name, path) for the metallib

    if args.helpers:
        dxc = shutil.which(args.dxc)
        if not dxc:
            print(f"warning: {args.dxc} not found; HLSL helper passes skipped", file=sys.stderr)
        else:
            helpers = [(name, ()) for name in HELPERS]
            helpers.append(("resolve_scale", ("RESOLVE_SCALE_ANY_FORMAT",)))
            helpers.extend(("aa_post", (f"AA_PASS_{v}",)) for v in ("FXAA", "SMAA_EDGE", "SMAA_WEIGHT", "SMAA_BLEND"))
            for helper, defines in helpers:
                spv = work / "helper.spv"
                subprocess.run([dxc, "-spirv", "-T", "cs_6_0", "-E", "main", "-fspv-target-env=vulkan1.3", "-O3",
                                *("-D" + d for d in defines), str(D3D / f"{helper}.hlsl"), "-Fo", str(spv)], check=True)
                jobs.append(Job(-1, 0, "comp", "_".join(("h3", helper, *defines)), spv.read_bytes()))

    packed, skipped = pack_jobs(args.pack, args.module)
    jobs += packed
    source_crc = table_crc(args.pack[0]) if args.pack else 0

    total = len(jobs)
    done = 0
    results = {}

    def progress(step):
        if args.progress and total:
            print(f"PROGRESS {done * 100 // total} {step} {done}/{total}", flush=True)

    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        futures = {pool.submit(translate_and_check, args, job, work): job for job in jobs}
        for future in as_completed(futures):
            job = futures[future]
            path, error = future.result()
            done += 1
            if error:
                failures.append((job, "translate", error))
            else:
                results[job.name] = path
            progress("Translating shaders")
    translated = time.monotonic()

    ok = [job for job in jobs if job.name in results]
    if args.msl_archive:
        model = {v: k for k, v in STAGES.items()}
        write_archive(args.msl_archive, [(job.key, model[job.stage], results[job.name].read_text())
                                         for job in ok if job.index >= 0], source_crc)
    if args.validate or args.output:
        if args.output:  # presentation shaders live in the same library
            sources.append(("metal_rect", D3D / "metal_rect.metal"))
        sources += [(job.name, results[job.name]) for job in ok]
        done = 0
        air = {}
        by_name = {job.name: job for job in ok}
        with ThreadPoolExecutor(max_workers=args.jobs) as pool:
            futures = {pool.submit(compile_air, args, path, work): name for name, path in dict(sources).items()}
            for future in as_completed(futures):
                name = futures[future]
                obj, error = future.result()
                done += 1
                if error:
                    failures.append((by_name.get(name) or Job(-1, 0, "?", name, b""), "compile", error))
                else:
                    air[name] = obj
                progress("Compiling Metal shaders")
        if args.output:
            archive = work / "halo3.metalar"
            objs = [str(air[name]) for name, _ in dict(sources).items() if name in air]
            for start in range(0, len(objs), 128):
                subprocess.run(["xcrun", "-sdk", "macosx", "metal-ar", "rcs", str(archive), *objs[start:start + 128]],
                               check=True)
            # Keep a previous good library intact on a linker failure.
            subprocess.run(["xcrun", "-sdk", "macosx", "metallib", str(archive), "-o", str(work / "out.metallib")],
                           check=True)
            os.replace(work / "out.metallib", args.output)
    if args.msl_only:
        args.msl_only.mkdir(parents=True, exist_ok=True)
        for job in ok:
            shutil.copyfile(results[job.name], args.msl_only / f"{job.name}.metal")

    elapsed = time.monotonic() - started
    skipped_total = sum(len(v) for v in skipped.values())
    report = args.failures_report
    lines = [f"# {len(failures)} failures of {total} unique modules"]
    for job, step, error in sorted(failures, key=lambda f: f[0].name):
        lines.append(f"{job.name}\tindex={job.location()}\tstage={job.stage}\tstep={step}")
        lines += [f"    {line}" for line in error]
    if report:
        report.parent.mkdir(parents=True, exist_ok=True)
        report.write_text("\n".join(lines) + "\n")
    for (stage, pack), indices in skipped.items():
        source = f" in {pack}" if pack else ""
        print(f"skipped {len(indices)} {SKIPPED_STAGES[stage]} modules{source}: {indices}", file=sys.stderr)
    print(f"modules: {total} unique translated-target, {len(ok)} translated, "
          f"{sum(1 for f in failures if f[1] == 'translate')} spirv-cross failures, "
          f"{sum(1 for f in failures if f[1] == 'compile')} metal compile failures, {skipped_total} skipped; "
          f"translate {translated - started:.1f}s, total {elapsed:.1f}s" + (f"; report {report}" if report else ""))
    for line in lines[1:12]:
        print(line, file=sys.stderr)
    for path in (args.msl_archive, args.output):
        if path:
            print(path)
    if len(failures) > args.max_failures:
        print(f"error: {len(failures)} failures exceed --max-failures {args.max_failures}", file=sys.stderr)
        return 1
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--output", type=Path, help="write a metallib (needs xcrun metal)")
    parser.add_argument("--msl-archive", type=Path, help="write an H3MS archive of MSL sources")
    parser.add_argument("--msl-only", type=Path, help="write loose .metal sources into a directory")
    parser.add_argument("--validate", action="store_true", help="compile every module with xcrun metal (no metallib)")
    parser.add_argument("--helpers", action="store_true", help="translate the renderer HLSL compute passes (needs dxc)")
    parser.add_argument("--pack", type=Path, action="append", default=[],
                        help="translate the shader modules of an H3SP pack (version 2, or 3 with ABI 5); repeatable")
    parser.add_argument("--module", type=int, action="append",
                        help="select a module index of a single --pack; repeatable (default: all)")
    parser.add_argument("--cache", type=Path, help="per-module cache directory (incremental re-runs)")
    parser.add_argument("-j", "--jobs", type=int, default=os.cpu_count() or 1)
    parser.add_argument("--max-failures", type=int, default=0, help="exit non-zero when failures exceed this")
    parser.add_argument("--failures-report", type=Path, help="failure report (default: <output>.failures.txt)")
    parser.add_argument("--progress", action="store_true", help="print PROGRESS <pct> lines")
    parser.add_argument("--spirv-cross", default="spirv-cross")
    parser.add_argument("--dxc", default="dxc")
    args = parser.parse_args()
    if args.module and not args.pack:
        parser.error("--module requires --pack")
    if args.module and len(args.pack) > 1:
        parser.error("--module needs a single --pack: module indices are per pack")
    target = args.output or args.msl_archive or args.msl_only
    if not target:
        parser.error("one of --output, --msl-archive or --msl-only is required")
    for name in ("output", "msl_archive", "msl_only", "cache", "failures_report"):
        if getattr(args, name):
            setattr(args, name, getattr(args, name).resolve())
    if args.cache:
        args.cache = args.cache / CACHE_TAG
        args.cache.mkdir(parents=True, exist_ok=True)
    if not args.failures_report and (args.output or args.msl_archive):
        args.failures_report = (args.output or args.msl_archive).with_name(
            (args.output or args.msl_archive).name + ".failures.txt")
    scratch = (args.output or args.msl_archive or args.msl_only).parent
    scratch.mkdir(parents=True, exist_ok=True)
    args.jobs = max(1, args.jobs)
    spirv_cross = shutil.which(args.spirv_cross)
    if not spirv_cross:
        parser.exit(2, f"error: spirv-cross not found: {args.spirv_cross} (brew install spirv-cross)\n")
    args.spirv_cross = spirv_cross
    if args.output or args.validate:
        r = subprocess.run(["xcrun", "-sdk", "macosx", "metal", "--version"], capture_output=True, text=True)
        if r.returncode != 0:
            parser.exit(2, "error: xcrun metal is unavailable (install Xcode and run "
                           "`xcodebuild -downloadComponent MetalToolchain`); --msl-archive needs only spirv-cross\n"
                           + "".join(tail(r.stderr, 2)) + "\n")
    try:
        with tempfile.TemporaryDirectory(dir=scratch) as work:
            return build(args, Path(work))
    except (OSError, ValueError, zlib.error) as error:
        parser.exit(1, f"error: {error}\n")


if __name__ == "__main__":
    sys.exit(main())
