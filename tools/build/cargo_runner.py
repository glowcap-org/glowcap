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
in its own process and deadline, four at a time, replaying output only on
failure; it takes no libtest arguments, and it reports `#[ignore]` tests as
ignored without running them. A case the runner cannot start or
supervise, or an interrupt or termination of the runner, starts no further
case and signals every running one, which its supervisor then stops, so no
case outlives the runner.

Exit status: the executable's, run-with-timeout's 124 when a deadline fires,
1 when `--each-case` lists no tests at all or cannot supervise a case, 128 plus the
signal after an interrupt or termination, and 2 for a malformed argument
list, before anything runs. Nothing is retried.
"""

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


def list_cases(timer: list[str], deadline: str, binary: str, *options: str) -> tuple[int, list[str]]:
    """The executable's exit status and the tests its terse listing names."""
    listing = subprocess.run(
        [*timer, deadline, binary, "--list", "--format=terse", *options], stdout=subprocess.PIPE, text=True
    )
    if listing.returncode:
        sys.stderr.write(listing.stdout)
    return listing.returncode, [
        line.removesuffix(": test") for line in listing.stdout.splitlines() if line.endswith(": test")
    ]


def run_each_case(timer: list[str], deadline: str, binary: str) -> int:
    code, listed = list_cases(timer, deadline, binary)
    if code:
        return code
    # A listing names `#[ignore]` tests too, and an ignored test run with
    # `--exact` exits 0 having run nothing.
    code, ignored = list_cases(timer, deadline, binary, "--ignored")
    if code:
        return code
    if not listed:
        print(f"{binary} listed no test cases", file=sys.stderr)
        return 1
    cases = [case for case in listed if case not in ignored]

    print(f"Running {len(cases)} process tests with a {deadline} deadline per case", flush=True)
    if ignored:
        print(f"{len(ignored)} ignored, not run: {', '.join(ignored)}", flush=True)
    if not cases:
        print(f"0 passed, 0 failed, {len(ignored)} ignored", flush=True)
        return 0

    stopping = threading.Event()
    running: set[subprocess.Popen[bytes]] = set()
    guard = threading.Lock()
    interrupted: list[int] = []
    unsupervised: list[str] = []

    def stop(sig: int = signal.SIGTERM) -> None:
        """Start no further case and pass `sig` to every running supervisor,
        which relays it to its case and escalates to a kill."""
        with guard:
            stopping.set()
            for supervisor in running:
                try:
                    supervisor.send_signal(sig)
                except ProcessLookupError:
                    pass  # tolerant: the supervisor already exited, its case with it

    def run(case: str) -> int:
        with guard:
            if stopping.is_set():
                return 0
            try:
                supervisor = subprocess.Popen([*timer, "--quiet-success", deadline, binary, "--exact", case])
            except OSError as error:
                unsupervised.append(f"{case}: {error}")
                failed = True
            else:
                running.add(supervisor)
                failed = False
        if failed:
            stop()
            return 1
        code = supervisor.wait()
        with guard:
            running.discard(supervisor)
        if code and not stopping.is_set():
            print(f"{case} exited with status {code}", file=sys.stderr)
        return code

    def interrupt(sig: int, _frame: object) -> None:
        interrupted.append(sig)
        stop(sig)

    relayed = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
    previous = {sig: signal.signal(sig, interrupt) for sig in relayed}
    cpus = len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else (os.cpu_count() or 1)
    try:
        with ThreadPoolExecutor(max_workers=min(4, cpus)) as workers:
            codes = list(workers.map(run, cases))
    finally:
        for sig, handler in previous.items():
            signal.signal(sig, handler)
    if interrupted:
        return 128 + interrupted[0]
    for failure in unsupervised:
        print(f"cargo_runner.py: cannot supervise {failure}", file=sys.stderr)
    if unsupervised:
        return 1
    failed = sum(1 for code in codes if code)
    print(f"{len(cases) - failed} passed, {failed} failed, {len(ignored)} ignored", flush=True)
    return next((code for code in codes if code), 0)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
