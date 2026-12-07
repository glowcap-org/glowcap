"""Prove the host front waits through repeated stop signals on its PTY.

Called by build-front.sh with the front path and its mock Docker log.
"""

import os
import pty
import signal
import sys
import time
from pathlib import Path


def wait_for(condition, failure):
    deadline = time.monotonic() + 5
    while not (value := condition()):
        if time.monotonic() > deadline:
            sys.exit(failure)
        time.sleep(0.02)
    return value


def main():
    front, log, lost = sys.argv[1:]
    client = Path(log + ".client")
    release = Path(log + ".release")
    child, terminal = pty.fork()
    if child == 0:
        os.chdir("/")
        os.execv(front, [front, "zig", "build", "rooms-dev"])

    def poll_front():
        result = os.waitpid(child, os.WNOHANG)
        return result if result[0] else None

    reaped = False
    try:
        wait_for(client.exists, "service front never reached its container command")
        if lost == "terminal":
            os.close(terminal)
            terminal = None
            expected_status = 129
        else:
            os.kill(int(client.read_text()), signal.SIGKILL)
            expected_status = 137
        wait_for(Path(log).exists, "front never forwarded the stop to Docker")
        os.kill(child, signal.SIGTERM)
        time.sleep(0.1)
        reaped, status = os.waitpid(child, os.WNOHANG)
        if reaped:
            sys.exit(f"service front exited after a repeated stop with wait status {status}")
        release.touch()
        reaped, status = wait_for(poll_front, "service front kept running after Docker exited")
        if not Path(log + ".retired").is_file():
            sys.exit("the mock Docker client did not complete shutdown")
        if not os.WIFEXITED(status) or os.WEXITSTATUS(status) != expected_status:
            sys.exit(f"losing the {lost} ended the service front with wait status {status}")
    finally:
        release.touch()
        if terminal is not None:
            os.close(terminal)
        if not reaped:
            os.kill(child, signal.SIGKILL)
            os.waitpid(child, 0)


if __name__ == "__main__":
    main()
