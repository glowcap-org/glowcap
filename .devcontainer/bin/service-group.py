"""Run a service step and return once every process it left in its group ends.

The development front (`run.sh`) runs each service build, such as
`zig build rooms-dev`, through this command. Arguments are the command to run.
Ctrl-C reaches the whole foreground process group, and the build ends at once
while the service it started still stops its own children. Returning then
would hand the terminal back, hang up the stopping service, and let the next
start meet a port or state directory still in use. So after the command ends,
this process waits for the rest of its process group, for at most
`STOP_BOUND_S` seconds, and names what still runs if that bound passes.

The group is the service's only when this process or the shell that wraps it
leads it, as the front's `docker exec` and an interactive shell's job arrange.
A caller that runs this process in its own group, such as a script, holds
processes the service never started, so the wait is skipped and stopping
stays that caller's. Signals reach every member of the group from the
terminal or from the front, so this process forwards none and outlives them. Its exit status is the
command's (128 plus the signal number for a signal death). Membership comes
from `ps`, which the container and every supported host provide.

While it supervises, this process also holds a shared lock on the service lock
file (GLOWCAP_SERVICE_LOCK_FILE, default .local/glowcap-service.lock), which
`cache.sh prune` asks before it removes what a service rebuilds from. A start
during a prune waits for it, and Ctrl-C ends the wait. `--lock-file` alone
prints the file's path and runs nothing.
"""

from __future__ import annotations

import fcntl
import os
import shlex
import signal
import subprocess
import sys
import time
from typing import NoReturn

NAME = "glowcap-dev"
# Longer than rooms-dev's own bounded shutdown, which retires its dev bot, the
# bot's session, Vite, and the backend one after another.
STOP_BOUND_S = 120.0
NOTICE_AFTER_S = 2.0
POLL_S = 0.1
# Service lock descriptors, held open until this process exits.
HELD_LOCKS: list[int] = []


def fail(message: str, status: int) -> NoReturn:
    print(f"{NAME}: {message}", file=sys.stderr)
    raise SystemExit(status)


def say(message: str) -> None:
    try:
        print(f"{NAME}: {message}", file=sys.stderr, flush=True)
    except OSError:
        # tolerant: a closed terminal loses only this progress line.
        pass


def service_lock_file() -> str:
    return os.environ.get("GLOWCAP_SERVICE_LOCK_FILE", ".local/glowcap-service.lock")


def hold_service_lock(argv: list[str]) -> None:
    """Hold a shared lock on the service lock file while this process lives.

    Services of one worktree share the lock, so `cache.sh prune`, which takes
    it exclusively, refuses while any runs, and a service that starts during a
    prune waits here for it. The file's text names each holder and is
    advisory: the lock is the fact. The first holder starts the text afresh,
    and the descriptor is not inheritable, so the lock ends with this
    process."""
    path = service_lock_file()
    try:
        os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
        fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_APPEND, 0o600)
        try:
            # Nobody holds it: drop the text of services that have ended.
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            os.ftruncate(fd, 0)
        except OSError:
            pass
        try:
            fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
        except BlockingIOError:
            say("waiting for a cache prune of this worktree to finish")
            fcntl.flock(fd, fcntl.LOCK_SH)
        os.write(fd, f"pid: {os.getpid()} command: {shlex.join(argv)}\n".encode())
        HELD_LOCKS.append(fd)
    except OSError as error:
        # best-effort: the lock only protects cache pruning, so a service
        # still starts, and a prune may then not see it.
        say(f"cannot hold the service lock {path}: {error}")


def spawn(argv: list[str]) -> subprocess.Popen[bytes]:
    try:
        return subprocess.Popen(argv)
    except FileNotFoundError:
        fail(f"command not found: {argv[0]}", 127)
    except PermissionError:
        fail(f"command is not executable: {argv[0]}", 126)
    except OSError as error:
        fail(f"cannot execute {argv[0]}: {error}", 126)


def remaining(group: int, ignored: set[int]) -> list[str] | None:
    """The live processes of `group` other than `ignored`, each as `pid command`,
    or None when `ps` cannot say."""
    try:
        listing = subprocess.Popen(
            ["ps", "-A", "-o", "pid=", "-o", "pgid=", "-o", "stat=", "-o", "comm="],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        )
    except OSError:
        return None
    out, _ = listing.communicate()
    if listing.returncode != 0:
        return None
    members = []
    for line in out.decode(errors="replace").splitlines():
        fields = line.split(None, 3)
        if len(fields) < 4 or not fields[0].isdigit() or not fields[1].isdigit():
            continue
        pid, pgid, stat, command = int(fields[0]), int(fields[1]), fields[2], fields[3]
        # A zombie has already ended and holds nothing a new start needs.
        if pgid != group or pid in ignored or pid == listing.pid or stat.startswith("Z"):
            continue
        members.append(f"{pid} {command}")
    return members


def drain(group: int, ignored: set[int]) -> None:
    started = time.monotonic()
    noticed = False
    while True:
        members = remaining(group, ignored)
        if members is None:
            say("cannot list this service's processes, so it may still be stopping")
            return
        if not members:
            return
        waited = time.monotonic() - started
        if waited >= STOP_BOUND_S:
            say(f"these processes were still running {STOP_BOUND_S:.0f} s after the service ended:")
            for member in members:
                say(f"  {member}")
            return
        if not noticed and waited >= NOTICE_AFTER_S:
            say("waiting for the service to stop")
            noticed = True
        time.sleep(POLL_S)


def outlive(_signum: int, _frame: object) -> None:
    pass


def main(argv: list[str]) -> int:
    if not argv:
        fail("command required", 2)
    if argv == ["--lock-file"]:
        print(service_lock_file())
        return 0
    # Before the handlers below, so a signal still ends a wait for a prune.
    try:
        hold_service_lock(argv)
    except KeyboardInterrupt:
        fail("interrupted while waiting for a cache prune", 130)
    # A handler rather than SIG_IGN, which the command would inherit and so
    # never stop on Ctrl-C. An exec resets a handler to the default.
    for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(signum, outlive)
    child = spawn(argv)
    status = child.wait()
    group, own = os.getpgrp(), {os.getpid(), os.getppid()}
    if group in own:
        drain(group, own)
    return 128 - status if status < 0 else status


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
