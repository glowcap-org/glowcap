"""Cargo target runner that holds each test executable to its own deadline.

Callers: the Rooms test steps in tools/build/rooms/, through
`cargo.addTestRunner` in tools/build/cargo.zig. Cargo invokes this file as
`target.'cfg(all())'.runner`, appending the test executable and its libtest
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
failure; it takes no libtest arguments.

Exit status: the executable's, run-with-timeout's 124 when a deadline fires,
1 when `--each-case` lists no tests, and 2 for a malformed argument list,
before anything runs. Nothing is retried.
"""

import os
import re
import subprocess
import sys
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


def run_each_case(timer: list[str], deadline: str, binary: str) -> int:
    listing = subprocess.run([*timer, deadline, binary, "--list", "--format=terse"], stdout=subprocess.PIPE, text=True)
    if listing.returncode:
        sys.stderr.write(listing.stdout)
        return listing.returncode
    cases = [line.removesuffix(": test") for line in listing.stdout.splitlines() if line.endswith(": test")]
    if not cases:
        print(f"{binary} listed no test cases", file=sys.stderr)
        return 1

    print(f"Running {len(cases)} process tests with a {deadline} deadline per case", flush=True)

    def run(case: str) -> int:
        result = subprocess.run([*timer, "--quiet-success", deadline, binary, "--exact", case])
        if result.returncode:
            print(f"{case} exited with status {result.returncode}", file=sys.stderr)
        return result.returncode

    cpus = len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else (os.cpu_count() or 1)
    with ThreadPoolExecutor(max_workers=min(4, cpus)) as workers:
        return next((code for code in workers.map(run, cases) if code), 0)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
