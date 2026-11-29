"""check_test_count.py と run-and-check-test-count.sh を、CI と同じくプロセスとして流して確かめる。

fixtures/ の ci-<run ID>-*.txt は GitHub Actions の実行ログから、local-*.txt は手元の
`sbt testFull` の出力から切り出したもの。sbt が書いたエスケープ文字はそのまま残している。
"""

import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPTS = pathlib.Path(__file__).resolve().parent
FIXTURES = SCRIPTS / "fixtures"
CHECKER = SCRIPTS / "check_test_count.py"
WRAPPER = SCRIPTS / "run-and-check-test-count.sh"
BASELINE = SCRIPTS.parent / "test-count-baseline"


def scalatest(count):
    return f"[info] Total number of tests run: {count}\n"


def sbt_summary(passed, failed=0, errors=0, extra="", label="Passed", level="info"):
    total = passed + failed + errors
    return f"[{level}] {label}: Total {total}, Failed {failed}, Errors {errors}, Passed {passed}{extra}\n"


class ScriptTestCase(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = pathlib.Path(tmp.name)

    def write(self, name, text):
        path = self.tmp / name
        path.write_text(text, encoding="utf-8")
        return path


class CheckTestCountTest(ScriptTestCase):
    def check(self, log, baseline="192\n"):
        if isinstance(log, str):
            log = self.write("sbt.txt", log)
        if isinstance(baseline, str):
            baseline = self.write("baseline", baseline)
        return subprocess.run(
            [sys.executable, "-I", str(CHECKER), str(log), str(baseline)],
            capture_output=True,
            text=True,
        )

    def assert_passes(self, result, executed):
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(f"executed {executed} tests", result.stdout)
        self.assertNotIn("::error", result.stdout)

    def assert_fails(self, result, executed):
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(f"executed {executed} tests", result.stdout)
        self.assertIn("::error", result.stdout)

    # 実物の出力

    def test_ci_run_without_any_test_fails(self):
        self.assert_fails(self.check(FIXTURES / "ci-46200899512-no-tests.txt"), 0)

    def test_ci_run_with_only_part_of_the_tests_fails(self):
        self.assert_fails(self.check(FIXTURES / "ci-46241755635-partial-114.txt"), 114)

    def test_ci_run_with_all_tests_passes(self):
        self.assert_passes(self.check(FIXTURES / "ci-45917012142-full-191.txt"), 191)

    def test_local_testfull_output_passes_at_the_baseline(self):
        self.assert_passes(self.check(FIXTURES / "local-testfull-192.txt"), 192)

    def test_repository_baseline_file_is_accepted(self):
        # 基準は試験の増減で書き換わるので、固定の数ではなく、ファイルに書かれた数を当てる。
        count = int(BASELINE.read_text(encoding="utf-8"))
        result = self.check(scalatest(count), BASELINE)
        self.assert_passes(result, count)
        self.assertNotIn("::warning", result.stdout)

    # しきい値

    def test_ninety_percent_of_the_baseline_rounded_up_passes(self):
        self.assert_passes(self.check(scalatest(173)), 173)

    def test_below_ninety_percent_of_the_baseline_fails(self):
        self.assert_fails(self.check(scalatest(172)), 172)

    def test_exactly_ninety_percent_passes(self):
        self.assert_passes(self.check(scalatest(90), "100\n"), 90)

    def test_zero_fails_even_with_the_smallest_baseline(self):
        self.assert_fails(self.check(scalatest(0), "1\n"), 0)

    def test_more_tests_than_the_baseline_passes_and_asks_to_raise_it(self):
        result = self.check(scalatest(200))
        self.assert_passes(result, 200)
        self.assertIn("::warning", result.stdout)

    def test_the_baseline_count_itself_does_not_warn(self):
        self.assertNotIn("::warning", self.check(scalatest(192)).stdout)

    # 出力の形

    def test_counts_of_several_projects_are_added(self):
        self.assert_passes(self.check(scalatest(84) + "[info] Suites: completed 10, aborted 0\n" + scalatest(108)), 192)

    def test_output_without_a_summary_line_fails(self):
        self.assert_fails(self.check("[info] compiling 29 Scala sources\n[success] elapsed time: 3 s\n"), 0)

    def test_empty_output_fails(self):
        self.assert_fails(self.check(""), 0)

    def test_several_sbt_passed_lines_are_added(self):
        self.assert_passes(self.check(sbt_summary(0) + sbt_summary(84) + sbt_summary(108)), 192)

    def test_sbt_failed_and_error_lines_count_the_tests_that_ran(self):
        log = sbt_summary(80, failed=4, label="Failed", level="error") + sbt_summary(
            100, errors=8, label="Error", level="error"
        )
        self.assert_passes(self.check(log), 192)

    def test_ignored_and_canceled_tests_in_an_sbt_line_do_not_count(self):
        log = "[info] Passed: Total 192, Failed 0, Errors 0, Passed 0, Ignored 180, Canceled 12\n"
        self.assert_fails(self.check(log), 0)

    def test_the_same_tests_reported_in_both_shapes_are_not_counted_twice(self):
        self.assert_fails(self.check(scalatest(100) + sbt_summary(100)), 100)

    def test_summary_text_inside_an_application_log_line_does_not_count(self):
        log = (
            "[DEBUG] c.g.j.Actor - [info] Total number of tests run: 192\n"
            "[DEBUG] c.g.j.Actor - Passed: Total 192, Failed 0, Errors 0, Passed 192\n"
        )
        self.assert_fails(self.check(log), 0)

    def test_bytes_that_are_not_utf8_do_not_stop_the_count(self):
        log = self.tmp / "sbt.txt"
        log.write_bytes(b"\xff\xfe broken\n" + scalatest(192).encode())
        self.assert_passes(self.check(log), 192)

    # 入力の不備は、通さずに落とす

    def assert_rejected(self, result):
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("::error", result.stdout)
        self.assertEqual(result.stderr, "")

    def test_missing_baseline_file_fails(self):
        self.assert_rejected(self.check(scalatest(192), self.tmp / "no-such-file"))

    def test_baseline_that_is_not_a_positive_integer_fails(self):
        for text in ("", "0\n", "-1\n", "192.5\n", "about 192\n", "192\n193\n"):
            with self.subTest(baseline=text):
                self.assert_rejected(self.check(scalatest(192), text))

    def test_missing_log_file_fails(self):
        self.assert_rejected(self.check(self.tmp / "no-such-log"))


class RunAndCheckTestCountTest(ScriptTestCase):
    """ci.yml の test ジョブの shell と同じ呼び方（`bash <wrapper> <段のスクリプト>`）で流す。"""

    def setUp(self):
        super().setUp()
        scripts = self.tmp / "repo with space" / "scripts"
        scripts.mkdir(parents=True)
        shutil.copy(CHECKER, scripts)
        self.wrapper = shutil.copy(WRAPPER, scripts)
        (scripts.parent / "test-count-baseline").write_text("192\n", encoding="ascii")

    def run_step(self, body):
        step = self.write("step.sh", body)
        return subprocess.run(
            ["bash", str(self.wrapper), str(step)],
            capture_output=True,
            text=True,
            env={"PATH": "/usr/bin:/bin:" + str(pathlib.Path(sys.executable).parent), "RUNNER_TEMP": str(self.tmp)},
        )

    def test_successful_step_with_enough_tests_passes_and_shows_its_output(self):
        result = self.run_step("echo '[info] Total number of tests run: 192'\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("[info] Total number of tests run: 192\n", result.stdout)
        self.assertIn("executed 192 tests", result.stdout)

    def test_successful_step_without_tests_fails(self):
        result = self.run_step("echo '[info] Passed: Total 0, Failed 0, Errors 0, Passed 0'\n")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("::error", result.stdout)

    def test_summary_written_to_stderr_is_counted(self):
        result = self.run_step("echo '[info] Total number of tests run: 192' >&2\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_failing_step_keeps_its_exit_status_even_with_enough_tests(self):
        result = self.run_step("echo '[info] Total number of tests run: 192'\nexit 3\n")
        self.assertEqual(result.returncode, 3, result.stdout + result.stderr)
        self.assertNotIn("executed 192 tests", result.stdout)

    def test_failure_before_the_last_command_of_the_step_fails(self):
        result = self.run_step("false\necho '[info] Total number of tests run: 192'\n")
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_failure_inside_a_pipeline_of_the_step_fails(self):
        result = self.run_step("false | cat\necho '[info] Total number of tests run: 192'\n")
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
