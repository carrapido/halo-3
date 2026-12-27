#!/usr/bin/env python3
import os
import subprocess
import sys
import tempfile
import time
import unittest
import unittest.mock
from pathlib import Path

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1] / "tools" / "metal"))
import shaders_test
from shaders_test import (COMPUTE, FRAGMENT, GEOMETRY, TESS_CONTROL, TESS_EVALUATION, VERTEX, failures_report,
                          function_name, module_hash, read_archive, spirv, version_2_pack, version_3_pack,
                          with_flipped_last_table_byte, with_word)

ALL_STAGES = (VERTEX, TESS_CONTROL, TESS_EVALUATION, GEOMETRY, FRAGMENT, COMPUTE)
MSL_BODY = "[[clang::optnone]] spvFMul float4 gl_Position [[position]]; set0 [[buffer(0)]]"
ARCHIVE_REVISION_WORD = 13
IGNORED_FOR_ONE_FAILURE_OF_TWO = (r"Ignoring .*halo3_shaders_performance\.pack: "
                                  r"1 of 2 shaders could not be translated")

FAKE_SHADERPACK = """#!/bin/sh
while [ "$1" != --out ]; do shift; done
cp "{xenos_pack}" "$2"
"""
FAKE_XEX2PE = """#!/bin/sh
cp "$1" "$2"
"""
FAKE_XISO = """#!/bin/sh
cp -R "{disc}/" "$4"
"""
SLOW_SPIRV_CROSS = """#!{python}
import os
import sys
import time
time.sleep(0.3)
os.execv({spirv_cross!r}, [{spirv_cross!r}, *sys.argv[1:]])
"""
SPIRV_CROSS_LOSING_ITS_INPUT = """#!{python}
import os
import sys
if {function!r} in sys.argv:
    os.remove(sys.argv[1])
    sys.exit(1)
os.execv({spirv_cross!r}, [{spirv_cross!r}, *sys.argv[1:]])
"""
SPIRV_CROSS_REFUSING_A_MODULE = """#!{python}
import os
import sys
if {function!r} in sys.argv:
    sys.exit("unsupported instruction")
os.execv({spirv_cross!r}, [{spirv_cross!r}, *sys.argv[1:]])
"""

launcher = None


def setUpModule():
    global launcher
    build = tempfile.TemporaryDirectory()
    unittest.addModuleCleanup(build.cleanup)
    subprocess.run(["/bin/sh", str(HERE / "build-launcher.sh"), build.name], check=True, stdout=subprocess.DEVNULL)
    launcher = Path(build.name) / "Halo3Launcher"


class LauncherTest(shaders_test.ToolTest):
    def setUp(self):
        super().setUp()
        self.data = self.scratch / "data"
        self.installed_archive = self.data / "shaders" / "halo3_xenos.msl.pack"
        self.installed_xenos_pack = self.data / "shaders" / "halo3_shaders.pack"
        self.performance_pack = self.data / "shaders" / "halo3_shaders_performance.pack"
        self.performance_pack.parent.mkdir(parents=True)
        self.xenos_pack = self.write_pack("xenos.pack", version_3_pack(*every_stage("xenos")))
        self.write_disc()
        self.write_disc_tools()

    def write_disc(self):
        self.disc = self.scratch / "disc"
        (self.disc / "maps").mkdir(parents=True)
        (self.disc / "default.xex").write_bytes(b"xex")
        (self.disc / "maps" / "mainmenu.map").write_bytes(b"map")

    def write_disc_tools(self):
        self.tools = self.scratch / "tools"
        self.tools.mkdir()
        self.write_tool("xex2pe", FAKE_XEX2PE)
        self.write_tool("shaderpack", FAKE_SHADERPACK.format(xenos_pack=self.xenos_pack))

    def write_tool(self, name, script):
        path = self.tools / name
        path.write_text(script)
        path.chmod(0o755)

    def set_up_game(self, msl_body=MSL_BODY):
        return self.run_launcher("--setup-only", str(self.disc), msl_body=msl_body)

    def set_up_game_from(self, iso):
        return self.run_launcher("--setup-only", str(iso), msl_body=MSL_BODY)

    def refresh_shaders(self, expected_status=0):
        return self.run_launcher("--refresh-shaders", msl_body=MSL_BODY, expected_status=expected_status)

    def run_launcher(self, *arguments, msl_body, expected_status=0):
        process = self.start_launcher(*arguments, spirv_cross=self.write_fake_spirv_cross(msl_body))
        return self.finish_launcher(process, expected_status)

    def start_launcher(self, *arguments, spirv_cross):
        environment = {**os.environ, "HOME": str(self.scratch), "HALO3_TOOLS_DIR": str(self.tools),
                       "HALO3_METAL_TOOLS_DIR": str(spirv_cross.parent)}
        process = subprocess.Popen([str(launcher), *arguments, "--data", str(self.data)], env=environment,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.addCleanup(process.kill)
        return process

    def finish_launcher(self, process, expected_status=0):
        stdout, stderr = process.communicate(timeout=60)
        self.assertEqual(process.returncode, expected_status, stderr)
        return subprocess.CompletedProcess(process.args, process.returncode, stdout, stderr)

    def write_spirv_cross_wrapper(self, script, **values):
        wrapped = self.write_fake_spirv_cross(MSL_BODY)
        path = self.scratch / "wrapper" / "spirv-cross"
        path.parent.mkdir(exist_ok=True)
        path.write_text(script.format(python=sys.executable, spirv_cross=str(wrapped), **values))
        path.chmod(0o755)
        return path

    def assert_archive_matches_tool(self, *packs, msl_body=MSL_BODY):
        self.assert_succeeded(self.run_tool(*packs, msl_body=msl_body))
        self.assertEqual(readable(self.installed_archive), readable(self.archive))
        self.assertEqual(self.installed_archive.read_bytes(), self.archive.read_bytes())


class SetupTest(LauncherTest):
    def test_xenos_pack_alone(self):
        self.set_up_game()

        self.assert_archive_matches_tool(self.xenos_pack)

    def test_installed_performance_pack_joins_the_archive(self):
        shared_with_xenos = spirv(VERTEX, "xenos")
        self.performance_pack.write_bytes(version_2_pack(*every_stage("performance"), shared_with_xenos))

        self.set_up_game()

        self.assert_archive_matches_tool(self.xenos_pack, self.performance_pack)

    def test_damaged_performance_pack_is_reported_and_left_out(self):
        damaged_packs = {
            "table CRC": with_flipped_last_table_byte(version_2_pack(spirv(COMPUTE))),
            "version 9": with_word(version_2_pack(spirv(COMPUTE)), 1, 9),
            "truncated": version_2_pack(spirv(COMPUTE))[:92],
        }
        for problem, pack in damaged_packs.items():
            with self.subTest(problem=problem):
                self.performance_pack.write_bytes(pack)

                result = self.set_up_game()

                self.assertRegex(result.stderr, f"halo3_shaders_performance.pack.*{problem}")
                self.assert_archive_matches_tool(self.xenos_pack)

    def test_setup_from_an_iso_replaces_the_disc_extracted_before(self):
        self.write_tool("xiso", FAKE_XISO.format(disc=self.disc))
        iso = self.scratch / "halo3.iso"
        iso.write_bytes(b"iso")
        self.set_up_game_from(iso)
        leftover = self.data / "disc" / "leftover"
        leftover.write_bytes(b"")

        self.set_up_game_from(iso)

        self.assertFalse(leftover.exists())
        self.assertTrue((self.data / "disc" / "maps" / "mainmenu.map").is_file())


class FailedModulesTest(LauncherTest):
    def test_a_few_failures_of_the_main_pack_are_left_out_and_listed(self):
        refused, translated = spirv(VERTEX, "refused"), kernels(19)
        self.write_pack("xenos.pack", version_3_pack(refused, *translated))

        self.set_up_game_refusing(refused)

        self.assertEqual(read_archive(self.installed_archive).keys, sorted(map(module_hash, translated)))
        report = failures_report(self.installed_archive)
        self.assertIn("# 1 failures of 20 unique modules\n", report)
        self.assertIn(function_name(module_hash(refused)), report)

    def test_performance_modules_do_not_make_up_for_failures_of_the_main_pack(self):
        self.performance_pack.write_bytes(version_2_pack(*kernels(20)))

        result = self.set_up_game_refusing(spirv(VERTEX, "xenos"), expected_status=1)

        self.assertIn("1 of 4 shaders could not be translated", result.stderr)
        self.assertFalse(self.installed_archive.exists())
        self.assertFalse((self.data / "setup.ready").exists())

    def test_main_modules_do_not_make_up_for_failures_of_the_performance_pack(self):
        refused = spirv(VERTEX, "performance")
        self.write_pack("xenos.pack", version_3_pack(*kernels(24)))
        self.performance_pack.write_bytes(version_2_pack(refused, spirv(COMPUTE, "performance")))

        result = self.set_up_game_refusing(refused)

        self.assertRegex(result.stderr, IGNORED_FOR_ONE_FAILURE_OF_TWO)
        self.assert_archive_matches_tool(self.xenos_pack)

    def set_up_game_refusing(self, module, expected_status=0):
        refusing = self.write_spirv_cross_wrapper(SPIRV_CROSS_REFUSING_A_MODULE,
                                                  function=function_name(module_hash(module)))
        return self.finish_launcher(self.start_launcher("--setup-only", str(self.disc), spirv_cross=refusing),
                                    expected_status)


class VertexStreamBufferTest(LauncherTest):
    def setUp(self):
        super().setUp()
        self.vertex = spirv(VERTEX, "performance")
        self.kernels = kernels(20)
        self.performance_pack.write_bytes(version_2_pack(self.vertex, *self.kernels))

    def test_module_using_the_first_vertex_stream_buffer_is_refused(self):
        self.assert_buffer_is_refused(2)

    def test_module_using_the_last_vertex_stream_buffer_is_refused(self):
        self.assert_buffer_is_refused(17)

    def test_buffer_above_the_vertex_streams_is_accepted(self):
        body = "constant x& [[buffer(18)]]"

        self.set_up_game(msl_body=body)

        self.assert_archive_matches_tool(self.xenos_pack, self.performance_pack, msl_body=body)

    def assert_buffer_is_refused(self, index):
        self.set_up_game(msl_body=f"constant x& [[buffer({index})]]")

        archive = read_archive(self.installed_archive)
        self.assertNotIn(module_hash(self.vertex), archive.keys)
        self.assertIn(module_hash(self.kernels[0]), archive.keys)
        self.assertIn(module_hash(spirv(VERTEX, "xenos")), archive.keys)
        report = Path(f"{self.installed_archive}.failures.txt").read_text()
        self.assertIn(shaders_test.function_name(module_hash(self.vertex)), report)
        self.assertIn("index=0 (halo3_shaders_performance.pack)", report)
        self.assertIn(f"buffer({index})", report)


class RefreshTest(LauncherTest):
    def setUp(self):
        super().setUp()
        self.set_up_game()

    def test_xenos_archive_is_kept(self):
        self.assert_refresh_keeps_the_archive()

    def test_archive_of_an_older_revision_is_rebuilt(self):
        self.make_the_archive_stale()

        self.refresh_shaders()

        self.assert_archive_matches_tool(self.xenos_pack)

    def test_archive_follows_the_performance_pack(self):
        for change in ("appears", "changes"):
            with self.subTest(change):
                self.performance_pack.write_bytes(version_2_pack(*every_stage(change)))

                self.refresh_shaders()

                self.assert_archive_matches_tool(self.xenos_pack, self.performance_pack)
                self.assert_refresh_keeps_the_archive()

        with self.subTest("disappears"):
            self.performance_pack.unlink()

            self.refresh_shaders()

            self.assert_archive_matches_tool(self.xenos_pack)
            self.assert_refresh_keeps_the_archive()

    def test_damaged_performance_pack_is_tried_once_until_it_is_replaced(self):
        complete = version_2_pack(*every_stage("performance"))
        self.performance_pack.write_bytes(with_flipped_last_table_byte(complete))

        self.assertIn("halo3_shaders_performance.pack", self.refresh_shaders().stderr)
        self.assert_refresh_keeps_the_archive()

        self.performance_pack.write_bytes(complete)
        self.refresh_shaders()
        self.assert_archive_matches_tool(self.xenos_pack, self.performance_pack)

    def test_mostly_untranslatable_performance_pack_is_tried_once_until_it_is_replaced(self):
        refused = spirv(VERTEX, "refused")
        self.performance_pack.write_bytes(version_2_pack(refused, spirv(COMPUTE, "translated")))

        result = self.run_launcher("--refresh-shaders", msl_body="constant x& [[buffer(2)]]")

        self.assertRegex(result.stderr, IGNORED_FOR_ONE_FAILURE_OF_TWO)
        self.assertIn(function_name(module_hash(refused)), failures_report(self.installed_archive))
        self.assert_archive_matches_tool(self.xenos_pack)
        self.assert_refresh_keeps_the_archive()

        self.performance_pack.write_bytes(version_2_pack(*every_stage("replacement")))
        self.refresh_shaders()
        self.assert_archive_matches_tool(self.xenos_pack, self.performance_pack)

    def test_main_pack_of_another_version_is_refused(self):
        for version in (2, 9):
            with self.subTest(version=version):
                stale = self.make_the_archive_stale()
                self.installed_xenos_pack.write_bytes(with_word(version_2_pack(spirv(COMPUTE)), 1, version))

                result = self.refresh_shaders(expected_status=1)

                self.assertRegex(result.stderr, rf"halo3_shaders\.pack.*version {version}\b")
                self.assertEqual(self.installed_archive.read_bytes(), stale)

    def test_failed_refresh_exits_with_status_1_and_keeps_the_archive(self):
        stale = self.make_the_archive_stale()
        self.installed_xenos_pack.write_bytes(self.installed_xenos_pack.read_bytes()[:-1])

        result = self.refresh_shaders(expected_status=1)

        self.assertIn("could not update the Metal shaders", result.stderr)
        self.assertEqual(self.installed_archive.read_bytes(), stale)

    def make_the_archive_stale(self):
        stale = with_word(self.installed_archive.read_bytes(), ARCHIVE_REVISION_WORD, 0)
        self.installed_archive.write_bytes(stale)
        return stale

    def assert_refresh_keeps_the_archive(self):
        before = self.installed_archive.stat()
        self.refresh_shaders()
        after = self.installed_archive.stat()
        self.assertEqual((after.st_ino, after.st_mtime_ns), (before.st_ino, before.st_mtime_ns))


class DefaultPackTest(LauncherTest):
    def test_installed_performance_pack_is_the_pack_the_game_draws_with(self):
        self.performance_pack.write_bytes(version_2_pack(*every_stage("performance")))
        self.set_up_game()

        self.assertTrue(Path(self.launch_setting("HALO3_SHADER_PACK")).samefile(self.performance_pack))

    def test_without_a_performance_pack_the_launch_names_no_pack(self):
        self.set_up_game()

        self.assertEqual(self.launch_setting("HALO3_SHADER_PACK"), "(unset)")

    def test_damaged_performance_pack_is_not_selected(self):
        complete = version_2_pack(*every_stage("performance"))
        self.performance_pack.write_bytes(with_flipped_last_table_byte(complete))
        self.set_up_game()

        self.assertEqual(self.launch_setting("HALO3_SHADER_PACK"), "(unset)")

    def test_mostly_untranslatable_performance_pack_is_not_selected(self):
        self.performance_pack.write_bytes(version_2_pack(spirv(VERTEX, "refused"), spirv(COMPUTE, "translated")))
        self.set_up_game(msl_body="constant x& [[buffer(2)]]")

        self.assertEqual(self.launch_setting("HALO3_SHADER_PACK"), "(unset)")

    def test_performance_pack_replaced_since_the_archive_was_built_is_not_selected(self):
        self.performance_pack.write_bytes(version_2_pack(*every_stage("performance")))
        self.set_up_game()
        self.performance_pack.write_bytes(version_2_pack(*every_stage("replacement"), spirv(COMPUTE, "more")))

        self.assertEqual(self.launch_setting("HALO3_SHADER_PACK"), "(unset)")

    def test_pack_named_by_the_launch_is_kept(self):
        self.performance_pack.write_bytes(version_2_pack(*every_stage("performance")))
        self.set_up_game()

        with unittest.mock.patch.dict(os.environ, {"HALO3_SHADER_PACK": str(self.installed_xenos_pack)}):
            self.assertEqual(self.launch_setting("HALO3_SHADER_PACK"), str(self.installed_xenos_pack))

    def launch_setting(self, name):
        printed = self.run_launcher("--print-launch", msl_body=MSL_BODY).stdout
        settings = dict(line.split("=", 1) for line in printed.splitlines() if "=" in line)
        return settings.get(name)


class ScratchTest(LauncherTest):
    def setUp(self):
        super().setUp()
        self.set_up_game()
        self.kernels = kernels(24)
        self.performance_pack.write_bytes(version_2_pack(*self.kernels))

    def test_two_launchers_at_once_both_translate_every_module(self):
        slow = self.write_spirv_cross_wrapper(SLOW_SPIRV_CROSS)
        first = self.start_launcher("--refresh-shaders", spirv_cross=slow)
        self.wait_for_a_scratch_folder()
        second = self.start_launcher("--refresh-shaders", spirv_cross=slow)

        for process in (first, second):
            self.finish_launcher(process)

        self.assertEqual(failures_report(self.installed_archive), "# 0 failures of 28 unique modules\n")
        self.assert_archive_matches_tool(self.xenos_pack, self.performance_pack)

    def test_module_that_lost_its_scratch_file_is_translated_at_the_next_refresh(self):
        lost = spirv(VERTEX, "lost")
        self.performance_pack.write_bytes(version_2_pack(lost, *self.kernels))
        losing = self.write_spirv_cross_wrapper(SPIRV_CROSS_LOSING_ITS_INPUT, function=function_name(module_hash(lost)))
        archive_before = self.installed_archive.read_bytes()

        self.finish_launcher(self.start_launcher("--refresh-shaders", spirv_cross=losing), expected_status=1)

        self.assertEqual(self.installed_archive.read_bytes(), archive_before)
        self.refresh_shaders()
        self.assert_archive_matches_tool(self.xenos_pack, self.performance_pack)

    def test_scratch_of_a_dead_launcher_is_removed_and_of_a_live_one_is_kept(self):
        dead, live = self.write_scratch_of(dead_process_id()), self.write_scratch_of(os.getpid())

        self.refresh_shaders()

        self.assertEqual([path for path in dead if path.exists()], [])
        self.assertEqual([path for path in live if not path.exists()], [])

    def write_scratch_of(self, process_id):
        folder = self.data / "shaders" / "msl-cache" / "msl3" / f"msl-work.{process_id}.tmp"
        archive = Path(f"{self.installed_archive}.{process_id}.tmp")
        folder.mkdir()
        (folder / "module.spv").write_bytes(b"spv")
        archive.write_bytes(b"archive")
        return folder, archive

    def wait_for_a_scratch_folder(self):
        deadline = time.monotonic() + 30
        while not any(self.data.glob("shaders/**/msl-work*.tmp")):
            self.assertLess(time.monotonic(), deadline, "the launcher never started translating")
            time.sleep(0.005)


def every_stage(name):
    return [spirv(stage, name) for stage in ALL_STAGES]


def kernels(count):
    return [spirv(COMPUTE, f"kernel{index}") for index in range(count)]


def dead_process_id():
    process = subprocess.Popen([sys.executable, "-c", ""])
    process.wait()
    return process.pid


def readable(path):
    archive = read_archive(path)
    return [(shaders_test.function_name(key), *archive.entries[key]) for key in archive.keys]


if __name__ == "__main__":
    unittest.main()
