"""tools/build/cargo_runner.py: the Cargo target runner, black-boxed.

A stand-in test executable answers the way a libtest binary does. Each case
runs the runner from a scratch working directory, as Cargo does from a crate
root, and reads only its exit status and output.
"""

import importlib.util
import os
import signal
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest
from pathlib import Path
from unittest import mock

RUNNER = Path(__file__).resolve().parent / "cargo_runner.py"

STAND_IN = textwrap.dedent("""\
    import sys, time
    arguments = sys.argv[1:]
    if arguments[:2] == ["--list", "--format=terse"]:
        if "--ignored" in arguments:
            sys.exit(0)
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
    print("arguments:", " ".join(arguments), flush=True)
    if "--sleep" in arguments:
        time.sleep(60)
    sys.exit(101 if "--fail" in arguments else 0)
""")

# Eight cases, each of which records its process id and then waits.
HANGING = textwrap.dedent("""\
    import os, signal, sys, time
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    arguments = sys.argv[1:]
    if arguments[:2] == ["--list", "--format=terse"]:
        if "--ignored" in arguments:
            sys.exit(0)
        for number in range(8):
            print(f"case{number}: test")
        sys.exit(0)
    open(f"pid-{arguments[1]}", "w").write(str(os.getpid()))
    time.sleep(60)
""")


def load_runner():
    spec = importlib.util.spec_from_file_location("cargo_runner", RUNNER)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def stop_runner(runner: subprocess.Popen[bytes]) -> None:
    """Ask a runner to stop, as a signal to it does, and kill it only if it stays."""
    if runner.poll() is None:
        runner.send_signal(signal.SIGTERM)
        try:
            runner.wait(timeout=10)
        except subprocess.TimeoutExpired:
            runner.kill()
            runner.wait()


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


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

    def test_each_case_reports_an_ignored_case_and_does_not_run_or_count_it(self):
        ignoring = self.directory / "ignoring"
        ignoring.write_text(
            f"#!{sys.executable}\n"
            "import sys\n"
            "a = sys.argv[1:]\n"
            "if a[:1] == ['--list']:\n"
            "    print('skipped: test')\n"
            "    if '--ignored' not in a:\n"
            "        print('ran: test')\n"
            "    sys.exit(0)\n"
            "print('case', a[1], 'ran')\n"
            "sys.exit(1 if a[1] == 'skipped' else 0)\n"
        )
        ignoring.chmod(0o755)
        result = self.run_runner("--each-case", "5s", str(ignoring))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Running 1 process tests", result.stdout)
        self.assertIn("1 ignored, not run: skipped", result.stdout)
        self.assertIn("1 passed, 0 failed, 1 ignored", result.stdout)

    def test_each_case_with_only_ignored_cases_runs_none_and_passes(self):
        ignoring = self.directory / "all-ignored"
        ignoring.write_text(
            f"#!{sys.executable}\nimport sys\nprint('skipped: test')\nsys.exit(0 if sys.argv[1] == '--list' else 1)\n"
        )
        ignoring.chmod(0o755)
        result = self.run_runner("--each-case", "5s", str(ignoring))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("1 ignored, not run: skipped", result.stdout)
        self.assertIn("0 passed, 0 failed, 1 ignored", result.stdout)

    def test_a_deadline_under_quiet_success_replays_the_stopped_output(self):
        result = self.run_runner("--quiet-success", "3s", str(self.executable), "--sleep")
        self.assertEqual(result.returncode, 124)
        self.assertIn("arguments: --sleep", result.stderr)
        self.assertIn("reached its 3s deadline", result.stderr)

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


class CargoRunnerCases(unittest.TestCase):
    """`--each-case` leaves no case running once the runner stops."""

    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.directory = Path(scratch.name)
        self.executable = self.directory / "hanging"
        self.executable.write_text(f"#!{sys.executable}\n{HANGING}")
        self.executable.chmod(0o755)
        self.addCleanup(self.kill_started)

    def kill_started(self) -> None:
        """Kill the group of every case a failed test left running. A case is not this
        test's child, so its supervisor or init reaps it and `alive` never sees a zombie."""
        for pid in self.started().values():
            try:
                os.killpg(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

    def started(self) -> dict[str, int]:
        """The process id each case that has begun recorded."""
        found: dict[str, int] = {}
        for record in self.directory.glob("pid-*"):
            text = record.read_text()
            if text:
                found[record.name] = int(text)
        return found

    def wait_for_started(self, count: int) -> None:
        deadline = time.monotonic() + 20
        while len(self.started()) < count:
            self.assertLess(time.monotonic(), deadline, "the cases never started")
            time.sleep(0.05)

    def assert_no_case_survives(self, pids: dict[str, int]) -> None:
        deadline = time.monotonic() + 15
        while any(alive(pid) for pid in pids.values()):
            self.assertLess(time.monotonic(), deadline, f"a case outlived the runner: {pids}")
            time.sleep(0.05)
        time.sleep(0.5)  # shows that something does not happen: no queued case started
        self.assertEqual(set(self.started()), set(pids), "a queued case started after the stop")

    def test_a_signal_stops_every_running_case_and_starts_no_other(self):
        for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            with self.subTest(signal=sig.name):
                for record in self.directory.glob("pid-*"):
                    record.unlink()
                runner = subprocess.Popen(
                    [sys.executable, str(RUNNER), "--each-case", "30s", str(self.executable)], cwd=self.directory
                )
                self.addCleanup(stop_runner, runner)
                self.wait_for_started(load_runner().default_workers())
                pids = self.started()
                runner.send_signal(sig)
                self.assertEqual(runner.wait(timeout=20), 128 + sig)
                self.assert_no_case_survives(pids)

    def test_a_case_that_cannot_be_supervised_stops_the_others(self):
        runner = load_runner()
        real = subprocess.Popen
        starts = []
        supervisors = []

        def refuse_the_third(argv, *arguments, **options):
            if "--exact" in argv:
                starts.append(argv[-1])
                if len(starts) == 3:
                    # The refusal arrives while the first two cases run.
                    self.wait_for_started(2)
                    raise OSError("refused")
                supervisors.append(real(argv, *arguments, **options))
                return supervisors[-1]
            return real(argv, *arguments, **options)

        with mock.patch.object(subprocess, "Popen", refuse_the_third):
            previous = os.getcwd()
            os.chdir(self.directory)
            try:
                # Four workers, whatever the host: the refused start arrives while two cases run.
                code = runner.run_each_case([sys.executable, str(runner.SUPERVISOR)], "30s", str(self.executable), 4)
            finally:
                os.chdir(previous)
        self.assertEqual(code, 1)
        self.assert_no_case_survives(self.started())
        self.assertLess(len(self.started()), 8)
        # The stop's SIGTERM ended the started cases, not their 30 second deadline.
        self.assertEqual(len(supervisors), 2)
        self.assertEqual([supervisor.returncode for supervisor in supervisors], [128 + signal.SIGTERM] * 2)

    def test_a_signal_that_lands_while_the_guard_is_held_stops_the_runner(self):
        runner = load_runner()
        real = subprocess.Popen
        sent: list[bool] = []

        def signal_inside_launch(argv, *arguments, **options):
            # `launch` holds the runner's lock around this call, on the main thread.
            if not sent:
                sent.append(True)
                os.kill(os.getpid(), signal.SIGTERM)
            return real(argv, *arguments, **options)

        def give_up(*_):
            raise AssertionError("the handler waited on a lock its own thread held")

        previous_alarm = signal.signal(signal.SIGALRM, give_up)
        previous_directory = os.getcwd()
        signal.setitimer(signal.ITIMER_REAL, 10)
        try:
            with mock.patch.object(subprocess, "Popen", signal_inside_launch):
                os.chdir(self.directory)
                code = runner.run_each_case([sys.executable, str(runner.SUPERVISOR)], "30s", str(self.executable), 4)
        finally:
            os.chdir(previous_directory)
            signal.setitimer(signal.ITIMER_REAL, 0)
            signal.signal(signal.SIGALRM, previous_alarm)
        self.assertEqual(code, 128 + signal.SIGTERM)

    def test_a_signal_during_the_listing_stops_it_without_a_traceback(self):
        slow = self.directory / "slow-listing"
        slow.write_text(
            f"#!{sys.executable}\nimport os, signal, time\nsignal.signal(signal.SIGINT, signal.SIG_DFL)\nopen('pid-listing', 'w').write(str(os.getpid()))\ntime.sleep(60)\n"
        )
        slow.chmod(0o755)
        runner = subprocess.Popen(
            [sys.executable, str(RUNNER), "--each-case", "30s", str(slow)], cwd=self.directory, stderr=subprocess.PIPE
        )
        self.addCleanup(stop_runner, runner)
        self.wait_for_started(1)
        pids = self.started()
        runner.send_signal(signal.SIGINT)
        _, errors = runner.communicate(timeout=20)
        self.assertEqual(runner.returncode, 128 + signal.SIGINT)
        self.assertNotIn(b"Traceback", errors)
        self.assert_no_case_survives(pids)


if __name__ == "__main__":
    unittest.main()
