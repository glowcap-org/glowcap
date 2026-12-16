"""The image registry CI signs in to, pulls from, and pushes to.

Imported by ci/image.py and ci/release_image.py. The registry sometimes refuses
a command it would accept a moment later. Signing in again is idempotent, a
pull names an immutable digest, and a push sends a tag whose content the
caller already fixed, so a later attempt can only reach the same state.
"""

import subprocess
import time

HOST = "ghcr.io"
ATTEMPTS = 3
RETRY_DELAY = 10


class Refused(Exception):
    """A registry answer a later attempt may change, such as a pushed tag the
    registry does not serve yet."""


def reason(error):
    """The last line a refused command printed, or its exit status."""
    said = error.stderr.decode(errors="replace") if isinstance(error.stderr, bytes) else error.stderr or ""
    lines = [line.strip() for line in said.splitlines() if line.strip()]
    return lines[-1] if lines else f"exited {error.returncode}"


def retried(what, attempt):
    """Return attempt(), calling it again after a refusal up to ATTEMPTS times.

    A refusal is a CalledProcessError or Refused, and the last one propagates.
    A command that runs out of time has spent its whole bound, so its
    TimeoutExpired is not retried. Each retry prints `what`, the attempt count,
    and the refusal's last line, never the command, so a secret passed on stdin
    stays out of the log.
    """
    for count in range(1, ATTEMPTS + 1):
        try:
            return attempt()
        except (subprocess.CalledProcessError, Refused) as error:
            if count == ATTEMPTS:
                raise
            said = str(error) if isinstance(error, Refused) else reason(error)
            print(f"{what} attempt {count}/{ATTEMPTS} failed: {said}. Trying again in {RETRY_DELAY}s.", flush=True)
            time.sleep(RETRY_DELAY)
