#!/usr/bin/env python3
import struct
import subprocess
import sys
import tempfile
import unittest
import zlib
from pathlib import Path

TOOL = Path(__file__).resolve().with_name("shaders.py")

PACK_MAGIC, SPIRV_MAGIC = 0x50533348, 0x07230203
ARCHIVE_MAGIC, ARCHIVE_HEADER, ARCHIVE_ENTRY = 0x534D3348, 64, 32
XENOS_ABI = 5

VERTEX, TESS_CONTROL, TESS_EVALUATION, GEOMETRY, FRAGMENT, COMPUTE = range(6)

ARGUMENT_BUFFERS = "set0 [[buffer(0)]] set1 [[buffer(1)]]"

FAKE_SPIRV_CROSS = """#!{python}
import sys
arguments = sys.argv[1:]
rename = arguments.index("--rename-entry-point")
name, stage = arguments[rename + 2], arguments[rename + 3]
with open(arguments[arguments.index("--output") + 1], "w") as output:
    output.write(stage + " " + name + " " + {body!r} + "\\n")
"""


class ToolTest(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.scratch = Path(scratch.name)
        self.archive = self.scratch / "out.msl.pack"

    def write_pack(self, name, data):
        path = self.scratch / name
        path.write_bytes(data)
        return path

    def write_fake_spirv_cross(self, body):
        path = self.scratch / "spirv-cross"
        path.write_text(FAKE_SPIRV_CROSS.format(python=sys.executable, body=body))
        path.chmod(0o755)
        return path

    def run_tool(self, *packs, options=(), msl_body=ARGUMENT_BUFFERS):
        pack_options = [argument for pack in packs for argument in ("--pack", str(pack))]
        command = [sys.executable, "-B", str(TOOL), *pack_options, "--msl-archive", str(self.archive),
                   "--spirv-cross", str(self.write_fake_spirv_cross(msl_body)), "--jobs", "2", *options]
        return subprocess.run(command, capture_output=True, text=True, timeout=60)

    def assert_succeeded(self, result):
        self.assertEqual(result.returncode, 0, result.stderr)

    def assert_refused(self, result, message):
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertRegex(result.stderr, message)
        self.assertFalse(self.archive.exists())


class VersionTwoPackTest(ToolTest):
    def test_every_metal_stage_is_translated_into_the_archive(self):
        modules = {stage: spirv(stage) for stage in (VERTEX, TESS_EVALUATION, FRAGMENT, COMPUTE)}
        pack = version_2_pack(*modules.values())

        result = self.run_tool(self.write_pack("v2.pack", pack))

        self.assert_succeeded(result)
        archive = read_archive(self.archive)
        self.assertEqual(archive.keys, sorted(module_hash(spv) for spv in modules.values()))
        for stage, stage_name in ((VERTEX, "vert"), (TESS_EVALUATION, "tese"), (FRAGMENT, "frag"), (COMPUTE, "comp")):
            key = module_hash(modules[stage])
            self.assertEqual(archive.stage(key), stage)
            self.assertEqual(archive.msl(key), f"{stage_name} {function_name(key)} {ARGUMENT_BUFFERS}\n")

    def test_archive_keeps_the_xenos_abi_and_the_pack_table_crc(self):
        pack = version_2_pack(spirv(COMPUTE))

        result = self.run_tool(self.write_pack("v2.pack", pack))

        self.assert_succeeded(result)
        archive = read_archive(self.archive)
        self.assertEqual(archive.abi, XENOS_ABI)
        self.assertEqual(archive.source_crc, struct.unpack_from("<I", pack, 15 * 4)[0])

    def test_stages_without_a_metal_equivalent_are_skipped_and_named(self):
        kernel = spirv(COMPUTE)
        pack = version_2_pack(kernel, spirv(TESS_CONTROL), spirv(GEOMETRY))

        result = self.run_tool(self.write_pack("v2.pack", pack))

        self.assert_succeeded(result)
        self.assertEqual(read_archive(self.archive).keys, [module_hash(kernel)])
        self.assertRegex(result.stderr, r"skipped 1 tessellation control modules: .*\b1\b")
        self.assertRegex(result.stderr, r"skipped 1 geometry \(rect-list\) modules: .*\b2\b")


class SeveralPacksTest(ToolTest):
    def test_version_2_and_version_3_packs_merge_into_one_archive(self):
        performance, xenos = spirv(VERTEX, "performance"), spirv(FRAGMENT, "xenos")

        result = self.run_tool(self.write_pack("v2.pack", version_2_pack(performance)),
                               self.write_pack("v3.pack", version_3_pack(xenos)))

        self.assert_succeeded(result)
        self.assertEqual(read_archive(self.archive).keys, sorted([module_hash(performance), module_hash(xenos)]))

    def test_module_hash_present_in_both_packs_is_stored_once(self):
        shared, own = spirv(COMPUTE, "shared"), spirv(COMPUTE, "own")

        result = self.run_tool(self.write_pack("v2.pack", version_2_pack(shared, own)),
                               self.write_pack("v3.pack", version_3_pack(shared)))

        self.assert_succeeded(result)
        self.assertEqual(read_archive(self.archive).keys, sorted([module_hash(shared), module_hash(own)]))

    def test_archive_keeps_the_table_crc_of_the_first_pack(self):
        first, second = version_2_pack(spirv(COMPUTE, "first")), version_3_pack(spirv(COMPUTE, "second"))

        result = self.run_tool(self.write_pack("first.pack", first), self.write_pack("second.pack", second))

        self.assert_succeeded(result)
        self.assertEqual(read_archive(self.archive).source_crc, struct.unpack_from("<I", first, 15 * 4)[0])

    def test_module_option_is_refused_with_several_packs(self):
        result = self.run_tool(self.write_pack("v2.pack", version_2_pack(spirv(COMPUTE, "performance"))),
                               self.write_pack("v3.pack", version_3_pack(spirv(COMPUTE, "xenos"))),
                               options=("--module", "0"))

        self.assertEqual(result.returncode, 2, result.stdout)
        self.assert_refused(result, "--module needs a single --pack")

    def test_skipped_modules_are_named_with_their_pack(self):
        performance = version_2_pack(spirv(COMPUTE, "performance"), spirv(GEOMETRY))
        xenos = version_3_pack(spirv(COMPUTE, "xenos"), spirv(TESS_CONTROL))

        result = self.run_tool(self.write_pack("v2.pack", performance), self.write_pack("v3.pack", xenos))

        self.assert_succeeded(result)
        self.assertIn("skipped 1 geometry (rect-list) modules in v2.pack: [1]\n", result.stderr)
        self.assertIn("skipped 1 tessellation control modules in v3.pack: [1]\n", result.stderr)

    def test_failures_report_names_the_pack_of_the_module(self):
        vertex = spirv(VERTEX, "performance")

        result = self.run_tool(self.write_pack("v2.pack", version_2_pack(vertex)),
                               self.write_pack("v3.pack", version_3_pack(spirv(FRAGMENT, "xenos"))),
                               options=("--max-failures", "1"), msl_body="constant x& [[buffer(2)]]")

        self.assert_succeeded(result)
        self.assertIn(f"{function_name(module_hash(vertex))}\tindex=0 (v2.pack)\tstage=vert\tstep=translate\n",
                      failures_report(self.archive))


class RefusedPackTest(ToolTest):
    def test_bad_table_crc_is_refused(self):
        pack = with_flipped_last_table_byte(version_2_pack(spirv(COMPUTE)))

        result = self.run_tool(self.write_pack("v2.pack", pack))

        self.assert_refused(result, "table CRC")

    def test_refusal_names_the_offending_pack(self):
        good = self.write_pack("good.pack", version_3_pack(spirv(COMPUTE, "good")))
        bad = self.write_pack("damaged.pack", with_flipped_last_table_byte(version_2_pack(spirv(COMPUTE, "bad"))))

        result = self.run_tool(good, bad)

        self.assert_refused(result, r"damaged\.pack")

    def test_unknown_version_is_refused(self):
        pack = with_word(version_2_pack(spirv(COMPUTE)), 1, 9)

        result = self.run_tool(self.write_pack("v9.pack", pack))

        self.assert_refused(result, r"version 9\b")


class VertexBufferIndexTest(ToolTest):
    def test_module_using_a_vertex_stream_buffer_index_is_left_out_and_reported(self):
        vertex, kernel = spirv(VERTEX), spirv(COMPUTE)
        pack = self.write_pack("v2.pack", version_2_pack(vertex, kernel))
        for index in (2, 17):
            with self.subTest(index=index):
                result = self.run_tool(pack, options=("--max-failures", "9"),
                                       msl_body=f"constant x& [[buffer({index})]]")

                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(read_archive(self.archive).keys, [module_hash(kernel)])
                self.assertEqual(failures_report(self.archive),
                                 "# 1 failures of 2 unique modules\n"
                                 f"{function_name(module_hash(vertex))}\tindex=0\tstage=vert\tstep=translate\n"
                                 f"    uses [[buffer({index})]]: buffers 2 to 17 belong to the vertex streams\n")

    def test_left_out_module_counts_against_max_failures(self):
        kernel = spirv(COMPUTE)
        pack = self.write_pack("v2.pack", version_2_pack(spirv(VERTEX), kernel))

        result = self.run_tool(pack, msl_body="constant x& [[buffer(2)]]")

        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("1 failures exceed --max-failures 0", result.stderr)
        self.assertEqual(read_archive(self.archive).keys, [module_hash(kernel)])

    def test_version_3_module_using_a_vertex_stream_buffer_index_is_kept(self):
        vertex = spirv(VERTEX)
        pack = self.write_pack("v3.pack", version_3_pack(vertex))

        result = self.run_tool(pack, msl_body="constant x& [[buffer(2)]]")

        self.assert_succeeded(result)
        self.assertEqual(read_archive(self.archive).keys, [module_hash(vertex)])
        self.assertEqual(failures_report(self.archive), "# 0 failures of 1 unique modules\n")

    def test_buffer_index_above_the_vertex_streams_is_accepted(self):
        pack = self.write_pack("v2.pack", version_2_pack(spirv(VERTEX)))

        result = self.run_tool(pack, msl_body="constant x& [[buffer(18)]]")

        self.assert_succeeded(result)


class PositionInvarianceTest(ToolTest):
    def test_vertex_stages_write_an_invariant_position(self):
        for stage in (VERTEX, TESS_EVALUATION):
            for declared in ("[[position]]", "[[position, invariant]]"):
                with self.subTest(stage=stage, declared=declared):
                    msl = self.translate(stage, f"float4 gl_Position {declared};")

                    self.assertIn("float4 gl_Position [[position, invariant]];", msl)

    def test_fragment_position_input_is_unchanged(self):
        msl = self.translate(FRAGMENT, "float4 gl_FragCoord [[position]]")

        self.assertIn("float4 gl_FragCoord [[position]]", msl)

    def test_version_3_position_is_unchanged(self):
        msl = self.translate(VERTEX, "float4 gl_Position [[position]];", build_pack=version_3_pack)

        self.assertIn("float4 gl_Position [[position]];", msl)

    def translate(self, stage, msl_body, build_pack=None):
        module = spirv(stage)
        pack = (build_pack or version_2_pack)(module)

        result = self.run_tool(self.write_pack("shaders.pack", pack), msl_body=msl_body)

        self.assert_succeeded(result)
        return read_archive(self.archive).msl(module_hash(module))


class VersionThreePackTest(ToolTest):
    def test_archive_is_written_as_before(self):
        fragment = spirv(FRAGMENT)
        key = module_hash(fragment)
        pack = version_3_pack(fragment)

        result = self.run_tool(self.write_pack("v3.pack", pack), msl_body="[[clang::optnone]] spvFMul")

        self.assert_succeeded(result)
        archive = read_archive(self.archive)
        self.assertEqual(archive.keys, [key])
        self.assertEqual(archive.stage(key), FRAGMENT)
        self.assertEqual(archive.msl(key), f"frag {function_name(key)} inline spvFMul\n")
        self.assertEqual(archive.abi, XENOS_ABI)
        self.assertEqual(archive.source_crc, struct.unpack_from("<I", pack, 21 * 4)[0])

    def test_module_option_selects_modules_by_index(self):
        first, second = spirv(COMPUTE, "first"), spirv(COMPUTE, "second")
        pack = self.write_pack("v3.pack", version_3_pack(first, second))

        result = self.run_tool(pack, options=("--module", "1"))

        self.assert_succeeded(result)
        self.assertEqual(read_archive(self.archive).keys, [module_hash(second)])

    def test_other_xenos_abi_is_refused(self):
        pack = with_word(version_3_pack(spirv(COMPUTE)), 4, XENOS_ABI - 1)

        result = self.run_tool(self.write_pack("v3.pack", pack))

        self.assert_refused(result, "ABI 4")


def spirv(execution_model, entry="main"):
    name = entry.encode() + b"\0"
    name += b"\0" * (-len(name) % 4)
    header = struct.pack("<5I", SPIRV_MAGIC, 0x00010000, 0, 2, 0)
    entry_point_word_count = 3 + len(name) // 4
    return header + struct.pack("<3I", entry_point_word_count << 16 | 15, execution_model, 1) + name


def version_2_pack(*modules):
    header_size, header_words = 96, 24
    table, blob = module_table_and_blob(modules)
    blob_offset = header_size + len(table)
    header = [0] * header_words
    header[:6] = PACK_MAGIC, 2, header_size, blob_offset + len(blob), len(modules), header_size
    for empty_table_offset_word in (7, 9, 11, 17, 19, 21, 23):
        header[empty_table_offset_word] = blob_offset
    header[12], header[13], header[15] = len(blob), blob_offset, zlib.crc32(table)
    return struct.pack(f"<{header_words}I", *header) + table + blob


def version_3_pack(*modules):
    header_size, header_words = 88, 22
    table, blob = module_table_and_blob(modules)
    blob_offset = header_size + len(table)
    header = [0] * header_words
    header[:7] = PACK_MAGIC, 3, header_size, blob_offset + len(blob), XENOS_ABI, len(modules), header_size
    header[19], header[20], header[21] = len(blob), blob_offset, zlib.crc32(table)
    return struct.pack(f"<{header_words}I", *header) + table + blob


def module_table_and_blob(modules):
    table, blob = bytearray(), bytearray()
    for spv in modules:
        packed = zlib.compress(spv)
        key = module_hash(spv)
        table += struct.pack("<6I", len(blob), len(packed), len(spv), zlib.crc32(spv), key & 0xffffffff, key >> 32)
        blob += packed
    return bytes(table), bytes(blob)


def module_hash(spv):
    value = 0xcbf29ce484222325
    for byte in spv:
        value = (value ^ byte) * 0x100000001b3 & 0xffffffffffffffff
    return value


def function_name(key):
    return f"h3_module_{key:016x}"


def with_word(pack, index, value):
    return pack[:index * 4] + struct.pack("<I", value) + pack[index * 4 + 4:]


def with_flipped_last_table_byte(pack):
    blob_offset, = struct.unpack_from("<I", pack, 13 * 4)
    damaged = bytearray(pack)
    damaged[blob_offset - 1] ^= 0xff
    return bytes(damaged)


class Archive:
    def __init__(self, abi, source_crc, keys, entries):
        self.abi, self.source_crc, self.keys, self.entries = abi, source_crc, keys, entries

    def stage(self, key):
        return self.entries[key][0]

    def msl(self, key):
        return self.entries[key][1]


def failures_report(archive):
    return Path(f"{archive}.failures.txt").read_text()


def read_archive(path):
    data = path.read_bytes()
    header = struct.unpack_from("<IIIIIIIIQIIIIII", data)
    magic, count, blob_offset, abi, source_crc = header[0], header[3], header[6], header[7], header[9]
    assert magic == ARCHIVE_MAGIC
    keys, entries = [], {}
    for index in range(count):
        key, offset, compressed, _, _, stage, _ = struct.unpack_from("<QIIIIII", data,
                                                                     ARCHIVE_HEADER + index * ARCHIVE_ENTRY)
        start = blob_offset + offset
        keys.append(key)
        entries[key] = stage, zlib.decompress(data[start:start + compressed]).decode()
    return Archive(abi, source_crc, keys, entries)


if __name__ == "__main__":
    unittest.main()
