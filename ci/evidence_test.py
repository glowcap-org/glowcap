"""Behaviour test for ci/evidence.py.

The record's fields, the dirty name, the note that only a clean checkout
gets, and the refusals. The caller owns the working directory, so the test
builds its own repository under a temporary directory and calls the module
from there, and once from a directory that is no repository at all.
"""

from __future__ import annotations

import contextlib
import hashlib
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import evidence

STARTED = "2026-10-19T00:00:00Z"
ROWS = [
    {"command": "zig build check", "exit": 0, "seconds": 3},
    {"command": "zig build runtime-check", "exit": 5, "seconds": 12},
]

# A hermetic git: no user or system config, so the maintainer's signing and
# hooks never reach the throwaway repository.
GIT_ENV = dict(
    os.environ,
    GIT_CONFIG_GLOBAL=os.devnull,
    GIT_CONFIG_NOSYSTEM="1",
    GIT_AUTHOR_NAME="evidence",
    GIT_AUTHOR_EMAIL="evidence@example.invalid",
    GIT_COMMITTER_NAME="evidence",
    GIT_COMMITTER_EMAIL="evidence@example.invalid",
)


def git(cwd: Path, *args: str) -> str:
    return subprocess.run(
        ["git", *args], cwd=cwd, env=GIT_ENV, check=True, capture_output=True, text=True
    ).stdout.strip()


class RecordTest(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.repo = Path(self.temporary.name).resolve() / "repo"
        self.repo.mkdir()
        git(self.repo, "init", "-q", "-b", "main")
        (self.repo / ".devcontainer").mkdir()
        self.pins = self.repo / ".devcontainer/pins.sh"
        self.pins.write_text("ZIG=0.17.0\n")
        (self.repo / ".devcontainer/checksums.sh").write_text("sum=1\n")
        (self.repo / "a.txt").write_text("one\n")
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-q", "-m", "first")
        self.commit = git(self.repo, "rev-parse", "HEAD")
        self.enter(self.repo)

    def enter(self, cwd: Path) -> None:
        """Run the module from `cwd`, under the hermetic git environment."""
        previous = Path.cwd()
        os.chdir(cwd)
        self.addCleanup(os.chdir, previous)
        patched = mock.patch.dict(os.environ, GIT_ENV)
        patched.start()
        self.addCleanup(patched.stop)

    def record(self, note: bool = False) -> tuple[Path, dict[str, Any]]:
        """What gates.py does when a run ends: build, write, and attach."""
        body = evidence.record(ROWS, STARTED, "failed")
        path = evidence.write(Path("zig-out/evidence"), body)
        if note and not body["dirty"]:
            evidence.attach_note(path, body["commit"])
        return path, body

    def test_clean_checkout_writes_the_record_and_its_note(self) -> None:
        path, body = self.record(note=True)
        self.assertEqual(path, self.repo / "zig-out/evidence" / f"{self.commit}.json")
        self.assertEqual(json.loads(path.read_text()), body)
        self.assertEqual(body["format"], 1)
        self.assertEqual(body["outcome"], "failed")
        self.assertEqual(body["started"], STARTED)
        self.assertEqual(body["commit"], self.commit)
        self.assertEqual(body["tree"], git(self.repo, "rev-parse", "HEAD^{tree}"))
        self.assertEqual(body["branch"], "main")
        self.assertFalse(body["dirty"])
        self.assertEqual(body["submodules"], [])
        self.assertEqual(
            body["toolchain"]["pins"][".devcontainer/pins.sh"], hashlib.sha256(self.pins.read_bytes()).hexdigest()
        )
        self.assertEqual(body["gates"], ROWS)
        note = git(self.repo, "notes", "--ref=refs/notes/evidence", "show", self.commit)
        self.assertEqual(json.loads(note), body)

    def test_dirty_checkout_is_named_and_gets_no_note(self) -> None:
        # A same-size edit can share Git's cached timestamp on a coarse
        # filesystem. Keep the source index racy so Git must inspect bytes.
        git(self.repo, "config", "core.trustctime", "false")
        git(self.repo, "config", "core.checkStat", "minimal")
        tracked = self.repo / "a.txt"
        stamp = tracked.stat().st_mtime_ns - 2_000_000_000
        os.utime(tracked, ns=(stamp, stamp))
        git(self.repo, "add", "a.txt")
        os.utime(self.repo / ".git/index", ns=(stamp, stamp))
        tracked.write_text("two\n")
        os.utime(tracked, ns=(stamp, stamp))
        path, body = self.record(note=True)
        self.assertEqual(path.name, f"{self.commit}-dirty.json")
        self.assertTrue(body["dirty"])
        self.assertNotEqual(body["tree"], git(self.repo, "rev-parse", "HEAD^{tree}"))
        self.assertEqual(git(self.repo, "diff", "--cached", "--name-only"), "")
        listing = subprocess.run(
            ["git", "notes", "--ref=refs/notes/evidence", "list"],
            cwd=self.repo,
            env=GIT_ENV,
            capture_output=True,
            text=True,
        )
        self.assertEqual(listing.stdout, "")

    def test_unignored_untracked_file_is_dirty_and_an_ignored_one_is_not(self) -> None:
        (self.repo / ".gitignore").write_text("scratch\nzig-out\n")
        git(self.repo, "add", ".gitignore")
        git(self.repo, "commit", "-q", "-m", "ignore")
        commit = git(self.repo, "rev-parse", "HEAD")
        (self.repo / "scratch").write_text("ignored\n")
        self.assertEqual(self.record()[0], self.repo / "zig-out/evidence" / f"{commit}.json")
        (self.repo / "b.txt").write_text("new\n")
        self.assertTrue(self.record()[0].name.endswith(f"{commit}-dirty.json"))
        self.assertEqual(git(self.repo, "diff", "--cached", "--name-only"), "")

    def test_detached_head_has_no_branch(self) -> None:
        git(self.repo, "checkout", "-q", "--detach")
        self.assertIsNone(self.record()[1]["branch"])

    def test_note_refusal_keeps_the_record_and_exits_three(self) -> None:
        # The notes ref names a blob, which git refuses to read as a notes
        # tree, under any user.
        blob = git(self.repo, "rev-parse", "HEAD:a.txt")
        git(self.repo, "update-ref", "refs/notes/evidence", blob)
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr), self.assertRaises(SystemExit) as refusal:
            self.record(note=True)
        self.assertEqual(refusal.exception.code, 3)
        self.assertIn("note not attached", stderr.getvalue())
        self.assertTrue((self.repo / "zig-out/evidence" / f"{self.commit}.json").exists())

    def test_outside_a_repository_exits_one(self) -> None:
        elsewhere = Path(self.temporary.name) / "elsewhere"
        elsewhere.mkdir()
        self.enter(elsewhere)
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr), self.assertRaises(SystemExit) as refusal:
            evidence.record(ROWS, STARTED, "passed")
        self.assertEqual(refusal.exception.code, 1)
        self.assertIn("git rev-parse", stderr.getvalue())


if __name__ == "__main__":
    unittest.main()
