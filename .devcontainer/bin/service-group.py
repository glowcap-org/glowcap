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

The rooms-dev build also uses --ordered to run its supervisor in a private
group. Only that supervisor sees a terminal signal, so it can stop its
dependents before their directory. If it exits with live group members, or
cannot finish shutdown, this front ends that whole group before returning.

While it supervises, this process also holds a shared lock on the service lock
file (GLOWCAP_SERVICE_LOCK_FILE, default .local/glowcap-service.lock), which
`cache.sh prune` asks before it removes what a service rebuilds from. A start
during a prune waits for it, and Ctrl-C ends the wait. `--lock-file` alone
prints the file's path and runs nothing.
"""

from __future__ import annotations

import errno
import fcntl
import os
import select
import shlex
import signal
import subprocess
import sys
import time
from collections.abc import Callable
from pathlib import Path
from typing import NoReturn

NAME = "glowcap-dev"
STOP_BOUND_S = 120.0
# rooms-dev allows 70 s for bots and their sessions, 5 s for Vite, and
# 105 s for the embedded session, directory, HTTP and optional Tor.
ORDERED_GRACE_S = 185.0
ORDERED_REAP_S = 4.0
ORDERED_WAIT_S = ORDERED_GRACE_S + ORDERED_REAP_S + 6.0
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


def spawn(
    argv: list[str], *, start_new_session: bool = False, preexec_fn: Callable[[], None] | None = None
) -> subprocess.Popen[bytes]:
    try:
        return subprocess.Popen(argv, start_new_session=start_new_session, preexec_fn=preexec_fn)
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


def drain(group: int, ignored: set[int], bound: float = STOP_BOUND_S) -> bool:
    started = time.monotonic()
    noticed = False
    while True:
        members = remaining(group, ignored)
        if members is None:
            say("cannot list this service's processes, so it may still be stopping")
            return False
        if not members:
            return True
        waited = time.monotonic() - started
        if waited >= bound:
            say(f"these processes were still running {bound:.0f} s after the service ended:")
            for member in members:
                say(f"  {member}")
            return False
        if not noticed and waited >= NOTICE_AFTER_S:
            say("waiting for the service to stop")
            noticed = True
        time.sleep(POLL_S)


def outlive(_signum: int, _frame: object) -> None:
    pass


def observe_exit(pid: int, timeout: float | None = None) -> bool:
    """Observe a child without reaping the PID that names its process group."""
    # Python before 3.13 does not expose waitid on macOS.
    if sys.platform == "darwin":
        exited = select.kevent(
            pid, filter=select.KQ_FILTER_PROC, flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT, fflags=select.KQ_NOTE_EXIT
        )
        with select.kqueue() as queue:
            try:
                queue.control([exited], 0, 0)
            except ProcessLookupError:
                return True
            return bool(queue.control(None, 1, timeout))
    flags = os.WEXITED | os.WNOWAIT
    if timeout is None:
        os.waitid(os.P_PID, pid, flags)
        return True
    deadline = time.monotonic() + timeout
    while os.waitid(os.P_PID, pid, flags | os.WNOHANG) is None:
        slack = deadline - time.monotonic()
        if slack <= 0:
            return False
        time.sleep(min(POLL_S, slack))
    return True


def ordered(argv: list[str]) -> int:
    """Relay one stop to the supervisor. Keep its PID reserved until cleanup."""
    if not argv:
        fail("ordered service command required", 2)
    relayed = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
    # The exit witness needs an unreaped child even if our caller ignored SIGCHLD.
    signal.signal(signal.SIGCHLD, signal.SIG_DFL)
    previous = signal.pthread_sigmask(signal.SIG_BLOCK, relayed)
    child = None
    stopping = False

    class StopRequested(Exception):
        pass

    def request_stop(_signum: int, _frame: object) -> None:
        nonlocal stopping
        if not stopping:
            stopping = True
            raise StopRequested

    def unblock_child() -> None:
        signal.pthread_sigmask(signal.SIG_SETMASK, previous)

    for sig in relayed:
        signal.signal(sig, request_stop)
    alive = False
    try:
        child = spawn(argv, start_new_session=True, preexec_fn=unblock_child)
        try:
            signal.pthread_sigmask(signal.SIG_SETMASK, previous)
            observe_exit(child.pid)
            stopping = True
        except StopRequested:
            try:
                os.kill(child.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            alive = not observe_exit(child.pid, ORDERED_GRACE_S)
            if alive:
                say("ordered service shutdown timed out")
    except ChildProcessError as error:
        # Without an unreaped leader we have no authority to signal this group.
        say(f"cannot establish ownership of the ordered service group: {error}")
        return 1
    except OSError as error:
        if child is None:
            raise
        stopping = True
        say(f"cannot observe ordered service exit: {error}")
        alive = True

    assert child is not None
    members = remaining(child.pid, {child.pid})
    if alive or members is None or members:
        say("ending processes left by the ordered service")
        try:
            os.killpg(child.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        deadline = time.monotonic() + ORDERED_REAP_S
        drain(child.pid, {child.pid}, ORDERED_REAP_S)
        try:
            child.wait(timeout=max(0, deadline - time.monotonic()))
        except subprocess.TimeoutExpired:
            say("the ordered service supervisor did not exit after SIGKILL")
        return 1
    status = child.wait()
    return 128 - status if status < 0 else status


def process_started(pid: int) -> str:
    # Linux's start tick is after the closing parenthesis of the command name.
    return Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[19]


def remove_empty_slot(slot: Path) -> bool:
    try:
        slot.rmdir()
        return True
    except FileNotFoundError:
        return True
    except OSError as error:
        if error.errno != errno.ENOTEMPTY:
            raise
        return False


def stop_host_owner(slot: Path) -> int:
    """Ask the exact container supervisor to stop, then wait on its pidfd."""
    deadline = time.monotonic() + 2
    record = slot / "owner"
    while True:
        # Revoking an empty slot also prevents a delayed Docker exec from
        # claiming it after this stop returns.
        if remove_empty_slot(slot):
            return 0
        try:
            pid_text, started = record.read_text().split()
            break
        except (FileNotFoundError, ValueError):
            if time.monotonic() >= deadline:
                fail("cannot read the container service supervisor record", 1)
            time.sleep(POLL_S)
    pid = int(pid_text)
    try:
        fd = os.pidfd_open(pid)
    except ProcessLookupError:
        if record.exists():
            fail("the container service supervisor disappeared before completing shutdown", 1)
        return 0
    try:
        try:
            command = Path(f"/proc/{pid}/cmdline").read_bytes().split(b"\0")
            if process_started(pid) != started or os.fsencode(slot) not in command:
                fail("the container service supervisor no longer owns its recorded process", 1)
            signal.pidfd_send_signal(fd, signal.SIGUSR1)
        except (ProcessLookupError, FileNotFoundError):
            if record.exists():
                fail("the container service supervisor disappeared before completing shutdown", 1)
            return 0
        if not select.select([fd], [], [], ORDERED_WAIT_S + ORDERED_REAP_S)[0]:
            fail("the container service supervisor did not finish shutdown", 1)
        if record.exists():
            fail("the container service supervisor exited without confirming shutdown", 1)
        return 0
    finally:
        os.close(fd)


class HostStop(Exception):
    """A stop interrupted the process that owns the service or its attach client."""


def host_owned(slot: Path, argv: list[str]) -> int:
    """Own the Docker PTY independently of the client attached to it."""
    if os.getpgrp() != os.getpid():
        fail("the container service supervisor needs its own process group", 1)
    child_started = False
    recorded = False
    retired = False
    stop_requested = False
    signals = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGUSR1)
    record = slot / "owner"

    def stop(signum: int, _frame: object) -> None:
        nonlocal stop_requested
        if not child_started:
            raise HostStop(signum)
        if not stop_requested:
            stop_requested = True
            os.killpg(os.getpgrp(), signal.SIGTERM if signum == signal.SIGUSR1 else signum)

    # Docker runs the supervisor in the PTY's group. Ctrl-C still reaches its
    # commands directly. SIGUSR1 is the recovery path when that PTY is lost.
    previous = signal.pthread_sigmask(signal.SIG_BLOCK, signals)
    try:
        for signum in signals:
            signal.signal(signum, stop)
        try:
            descriptor = os.open(record, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        except FileNotFoundError:
            return 143
        recorded = True
        with os.fdopen(descriptor, "w", encoding="ascii") as witness:
            witness.write(f"{os.getpid()} {process_started(os.getpid())}\n")
        signal.pthread_sigmask(signal.SIG_SETMASK, previous)
        hold_service_lock(argv)
        # Once a stop can no longer interrupt startup, it must be forwarded
        # only after the new child has joined our process group.
        signal.pthread_sigmask(signal.SIG_BLOCK, signals)
        try:
            child = spawn(argv, preexec_fn=lambda: signal.pthread_sigmask(signal.SIG_SETMASK, previous))
            child_started = True
        finally:
            signal.pthread_sigmask(signal.SIG_SETMASK, previous)
        status = child.wait()
        retired = drain(os.getpgrp(), {os.getpid()}, ORDERED_WAIT_S)
        if not retired:
            return 1
        return 128 - status if status < 0 else status
    except HostStop as stopped:
        signum = stopped.args[0]
        return 128 + (signal.SIGTERM if signum == signal.SIGUSR1 else signum)
    finally:
        if recorded and (not child_started or retired):
            record.unlink()
            remove_empty_slot(slot)


def attach_host(user: str, container: str, helper: str, slot: str, command: list[str]) -> int:
    """Keep the Docker client attached until the container is known to be done."""
    authority = ["docker", "exec", "--user", user, container, "python3", helper]
    shutdown = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
    interrupted = False

    def stop(signum: int, _frame: object) -> None:
        nonlocal interrupted
        if not interrupted:
            interrupted = True
            raise HostStop(signum)

    # Reserve a slot before Docker can start a detached command. Block signals
    # only while acquiring the attachment so a pending stop owns its cleanup.
    previous = signal.pthread_sigmask(signal.SIG_BLOCK, shutdown)
    client = None
    status = 1
    prepared = False
    try:
        for signum in shutdown:
            signal.signal(signum, stop)
        subprocess.run([*authority, "--prepare-host-owner", slot], check=True, timeout=10)
        prepared = True

        def unblock() -> None:
            signal.pthread_sigmask(signal.SIG_SETMASK, previous)

        client = spawn(command, preexec_fn=unblock)
        unblock()
        status = client.wait()
        interrupted = True
    except HostStop as stopped:
        status = 128 + stopped.args[0]
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        say(f"cannot prepare container service supervision: {error}")
    finally:
        interrupted = True
        signal.pthread_sigmask(signal.SIG_SETMASK, previous)
        try:
            if prepared:
                stopped = subprocess.run([*authority, "--stop-host-owner", slot], timeout=ORDERED_WAIT_S + 10)
                if stopped.returncode != 0:
                    status = 1
        except (OSError, subprocess.TimeoutExpired) as error:
            say(f"cannot confirm container service shutdown: {error}")
            status = 1
        finally:
            if client is not None:
                try:
                    client.wait(timeout=1)
                except subprocess.TimeoutExpired:
                    client.kill()
                    try:
                        client.wait(timeout=ORDERED_REAP_S)
                    except subprocess.TimeoutExpired:
                        say("the Docker attach client did not exit after SIGKILL")
                        status = 1
    return 128 - status if status < 0 else status


def main(argv: list[str]) -> int:
    if not argv:
        fail("command required", 2)
    if argv[0] == "--ordered":
        return ordered(argv[1:])
    if argv == ["--lock-file"]:
        print(service_lock_file())
        return 0
    if len(argv) >= 6 and argv[0] == "--attach-host":
        return attach_host(argv[1], argv[2], argv[3], argv[4], argv[5:])
    if len(argv) == 2 and argv[0] == "--prepare-host-owner":
        # The actual container must support recovering an exact process.
        fd = os.pidfd_open(os.getpid())
        try:
            signal.pidfd_send_signal(fd, 0)
        finally:
            os.close(fd)
        Path(argv[1]).mkdir(mode=0o700)
        return 0
    if len(argv) >= 3 and argv[0] == "--host-owner":
        return host_owned(Path(argv[1]), argv[2:])
    if len(argv) == 2 and argv[0] == "--stop-host-owner":
        return stop_host_owner(Path(argv[1]))
    bound = STOP_BOUND_S
    if argv[0] == "--wait-ordered":
        argv = argv[1:]
        if not argv:
            fail("service command required", 2)
        bound = ORDERED_WAIT_S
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
        drain(group, own, bound)
    return 128 - status if status < 0 else status


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
