"""Cargo target runner that holds each executable Cargo runs to its own deadline.

Callers: the Rooms test steps in tools/build/rooms/, through
`cargo.addTargetRunner` in tools/build/cargo.zig. Cargo invokes this file as
`target.'cfg(all())'.runner`, appending the executable and its
arguments after the options the step chose:

    cargo_runner.py [--each-case] [--quiet-success] <deadline> <executable> [libtest arguments...]

Cargo builds, waits on its build-directory and package-cache locks, and
supplies the executable, the crate working directory, the environment and the
loader paths before calling this, so the step that runs Cargo owns no deadline
of its own (`child_bounded`). The deadline here starts with the executable and
times the tests alone, through tools/run-with-timeout.py beside this file.

By default the executable runs once with the libtest arguments, and its output
passes through, or with `--quiet-success` is replayed only on failure.
`--each-case` lists the executable's tests and runs each as `--exact <case>`
in its own process and deadline, at most four at a time and fewer on a host
whose runner may use fewer cpus (`default_workers`), replaying output only on
failure; it takes no libtest arguments, and it reports `#[ignore]` tests as
ignored without running them. A case the runner cannot start or
supervise, or an interrupt, termination or hangup of the runner, starts no
further case and signals every running one, which its supervisor then stops,
so no case outlives a runner that a signal it handles stops.

Exit status: the executable's, run-with-timeout's 124 when a deadline fires,
1 when `--each-case` lists no tests at all or cannot supervise a case, 128 plus the
signal after an interrupt, termination or hangup, and 2 for a malformed argument
list, before anything runs. Nothing is retried.
"""

from __future__ import annotations

import os
import re
import signal
import subprocess
import sys
import threading
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

SUPERVISOR = Path(__file__).resolve().parents[1] / "run-with-timeout.py"
USAGE = "usage: cargo_runner.py [--each-case] [--quiet-success] <deadline> <executable> [libtest arguments...]"


def usage(message: str) -> int:
    print(f"cargo_runner.py: {message}\n{USAGE}", file=sys.stderr)
    return 2


def main(argv: list[str]) -> int:
    each_case = quiet_success = False
    rest = list(argv)
    while rest and rest[0].startswith("--"):
        option = rest.pop(0)
        if option == "--each-case":
            each_case = True
        elif option == "--quiet-success":
            quiet_success = True
        else:
            return usage(f"unknown option {option}")
    if len(rest) < 2:
        return usage("expected a deadline and an executable")
    deadline, binary, *arguments = rest
    if not re.fullmatch(r"[0-9]+(\.[0-9]+)?[smh]?", deadline):
        return usage(f"invalid deadline {deadline}")
    timer = [sys.executable, str(SUPERVISOR), "--kill-after", "2s"]
    if not each_case:
        # The supervisor takes this process's place, so a signal Cargo relays
        # reaches the one process that owns the executable's process group.
        quiet = ["--quiet-success"] if quiet_success else []
        os.execv(sys.executable, [*timer, *quiet, deadline, binary, *arguments])
    if arguments:
        return usage("--each-case selects its own cases and takes no libtest arguments")
    return run_each_case(timer, deadline, binary)


def default_workers() -> int:
    """How many cases `--each-case` runs at once: four, or the cpus it may use."""
    cpus = len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else (os.cpu_count() or 1)
    return min(4, cpus)


def run_each_case(timer: list[str], deadline: str, binary: str, workers: int | None = None) -> int:
    width = default_workers() if workers is None else workers
    stopping = threading.Event()
    running: set[subprocess.Popen[str]] = set()
    guard = threading.Lock()
    interrupted: list[int] = []
    unsupervised: list[str] = []

    def stop(sig: int = signal.SIGTERM) -> None:
        """Start nothing further and pass `sig` to every running supervisor,
        which relays it to its child and escalates to a kill."""
        with guard:
            stopping.set()
            for supervisor in running:
                try:
                    supervisor.send_signal(sig)
                except ProcessLookupError:
                    pass  # tolerant: the supervisor already exited, its child with it

    def launch(label: str, argv: list[str], **options: object) -> subprocess.Popen[str] | None:
        """Start one supervisor, or none once the runner is stopping or this one cannot start."""
        with guard:
            if stopping.is_set():
                return None
            try:
                supervisor = subprocess.Popen(argv, text=True, **options)  # type: ignore[call-overload]
            except OSError as error:
                unsupervised.append(f"{label}: {error}")
                stopping.set()  # before the guard opens, so no sibling starts in the gap
                supervisor = None
            else:
                running.add(supervisor)
        if supervisor is None:
            stop()
        return supervisor

    def finish(supervisor: subprocess.Popen[str]) -> None:
        with guard:
            running.discard(supervisor)

    def list_cases(*options: str) -> tuple[int, list[str]]:
        """The listing's exit status and the tests its terse output names."""
        supervisor = launch(
            "listing", [*timer, deadline, binary, "--list", "--format=terse", *options], stdout=subprocess.PIPE
        )
        if supervisor is None:
            return 1, []
        output, _ = supervisor.communicate()
        finish(supervisor)
        if supervisor.returncode and not stopping.is_set():
            sys.stderr.write(output)
        return supervisor.returncode, [
            line.removesuffix(": test") for line in output.splitlines() if line.endswith(": test")
        ]

    def run(case: str) -> int:
        supervisor = launch(case, [*timer, "--quiet-success", deadline, binary, "--exact", case])
        if supervisor is None:
            return 0 if not unsupervised else 1
        code = supervisor.wait()
        finish(supervisor)
        if code and not stopping.is_set():
            print(f"{case} exited with status {code}", file=sys.stderr)
        return code

    # A handler runs on the main thread, which may hold `guard` in `launch`, so
    # it only records the signal and wakes the watcher, which stops the cases.
    caught = threading.Event()

    def interrupt(sig: int, _frame: object) -> None:
        interrupted.append(sig)
        caught.set()

    def watch() -> None:
        caught.wait()
        if interrupted:
            stop(interrupted[0])

    def settled() -> int | None:
        """The exit status of a stopped runner, or None while it goes on."""
        if interrupted:
            return 128 + interrupted[0]
        for failure in unsupervised:
            print(f"cargo_runner.py: cannot supervise {failure}", file=sys.stderr)
        return 1 if unsupervised else None

    previous = {sig: signal.signal(sig, interrupt) for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)}
    watcher = threading.Thread(target=watch, daemon=True)
    watcher.start()
    try:
        code, listed = list_cases()
        if stopped := settled():
            return stopped
        if code:
            return code
        # A listing names `#[ignore]` tests too, and an ignored test run with
        # `--exact` exits 0 having run nothing.
        code, ignored = list_cases("--ignored")
        if stopped := settled():
            return stopped
        if code:
            return code
        if not listed:
            print(f"{binary} listed no test cases", file=sys.stderr)
            return 1
        cases = [case for case in listed if case not in ignored]

        print(f"Running {len(cases)} process tests with a {deadline} deadline per case", flush=True)
        if ignored:
            print(f"{len(ignored)} ignored, not run: {', '.join(ignored)}", flush=True)
        with ThreadPoolExecutor(max_workers=width) as pool:
            codes = list(pool.map(run, cases))
    finally:
        caught.set()
        watcher.join()
        for sig, handler in previous.items():
            signal.signal(sig, handler)
    if stopped := settled():
        return stopped
    failed = sum(1 for code in codes if code)
    print(f"{len(cases) - failed} passed, {failed} failed, {len(ignored)} ignored", flush=True)
    return next((code for code in codes if code), 0)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
