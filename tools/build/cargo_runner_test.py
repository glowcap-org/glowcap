"""tools/build/cargo_runner.py: the Cargo target runner, black-boxed.

A stand-in test executable answers the way a libtest binary does. Each case
runs the runner from a scratch working directory, as Cargo does from a crate
root, and reads only its exit status and output.
"""

import os
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest
from pathlib import Path

RUNNER = Path(__file__).resolve().parent / "cargo_runner.py"

STAND_IN = textwrap.dedent("""\
    import sys, time
    arguments = sys.argv[1:]
    if arguments == ["--list", "--format=terse"]:
        print("passes: test")
        print("sleeps: test")
        print("fails: test")
        sys.exit(0)
    if arguments[:1] == ["--exact"]:
        if arguments[1] == "sleeps":
            time.sleep(60)
        if arguments[1] == "fails":
            print("case failed")
            sys.exit(101)
        print("test result: ok. 1 passed;")
        sys.exit(0)
    print("arguments:", " ".join(arguments))
    if "--sleep" in arguments:
        time.sleep(60)
    sys.exit(101 if "--fail" in arguments else 0)
""")


class CargoRunner(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.directory = Path(scratch.name)
        self.executable = self.directory / "stand-in"
        self.executable.write_text(f"#!{sys.executable}\n{STAND_IN}")
        self.executable.chmod(0o755)

    def run_runner(self, *arguments: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(RUNNER), *arguments], cwd=self.directory, capture_output=True, text=True, timeout=40
        )

    def test_whole_executable_passes_its_arguments_and_output_through(self):
        result = self.run_runner("5s", str(self.executable), "--skip", "a::b")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "arguments: --skip a::b\n")

    def test_whole_executable_failure_keeps_its_status(self):
        result = self.run_runner("5s", str(self.executable), "--fail")
        self.assertEqual(result.returncode, 101)
        self.assertIn("arguments: --fail", result.stdout)

    def test_quiet_success_replays_output_only_on_failure(self):
        passed = self.run_runner("--quiet-success", "5s", str(self.executable))
        self.assertEqual((passed.returncode, passed.stdout, passed.stderr), (0, "", ""))
        failed = self.run_runner("--quiet-success", "5s", str(self.executable), "--fail")
        self.assertEqual(failed.returncode, 101)
        self.assertIn("arguments: --fail", failed.stderr)

    def test_deadline_stops_the_executable(self):
        started = time.monotonic()
        result = self.run_runner("4s", str(self.executable), "--sleep")
        self.assertEqual(result.returncode, 124)
        self.assertLess(time.monotonic() - started, 20)
        self.assertIn("reached its 4s deadline", result.stderr)

    def test_each_case_runs_every_listed_test_and_reports_the_failures(self):
        result = self.run_runner("--each-case", "4s", str(self.executable))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Running 3 process tests with a 4s deadline per case", result.stdout)
        self.assertIn("sleeps exited with status 124", result.stderr)
        self.assertIn("fails exited with status 101", result.stderr)
        self.assertNotIn("passes exited", result.stderr)

    def test_each_case_replays_the_output_of_a_failed_listing(self):
        broken = self.directory / "broken"
        broken.write_text(f"#!{sys.executable}\nprint('listing refused: no such fixture')\nraise SystemExit(3)\n")
        broken.chmod(0o755)
        result = self.run_runner("--each-case", "5s", str(broken))
        self.assertEqual(result.returncode, 3)
        self.assertIn("listing refused: no such fixture", result.stderr)

    def test_each_case_refuses_an_executable_with_no_tests(self):
        empty = self.directory / "empty"
        empty.write_text(f"#!{sys.executable}\n")
        empty.chmod(0o755)
        result = self.run_runner("--each-case", "5s", str(empty))
        self.assertEqual(result.returncode, 1)
        self.assertIn("listed no test cases", result.stderr)

    def test_malformed_arguments_are_refused_before_anything_runs(self):
        marker = self.directory / "ran"
        probe = self.directory / "probe"
        probe.write_text(f"#!{sys.executable}\nopen({str(marker)!r}, 'w').close()\n")
        probe.chmod(0o755)
        for arguments in (
            ("--each", "5s", str(probe)),
            ("5 seconds", str(probe)),
            ("5s",),
            ("--each-case", "5s", str(probe), "--exact", "a"),
        ):
            with self.subTest(arguments=arguments):
                result = self.run_runner(*arguments)
                self.assertEqual(result.returncode, 2)
                self.assertIn("usage: cargo_runner.py", result.stderr)
                self.assertFalse(os.path.exists(marker))


if __name__ == "__main__":
    unittest.main()
