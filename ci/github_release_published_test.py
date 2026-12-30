"""publish.yml accepts only a signed tag, run at its own commit, with a complete release.

These tests drive `github_release.py verify-tag` and `published` against
stubbed GitHub answers: the tag's signature, the commit the run started from
and checked out, main's validation, and the release's exact assets. They do not
reach GitHub.
"""

import os
import subprocess
import unittest
from unittest import mock

import github_release as RELEASE
from github_release_test import COMMIT, REPOSITORY, TAG, run_main, workdir


class Published(unittest.TestCase):
    def answers(self, **changes):
        assets = [{"name": name, "state": "uploaded"} for name in RELEASE.inventory(TAG)]
        return {
            f"git/ref/tags/{TAG}": {"object": {"type": "tag", "sha": "c" * 40}},
            "git/tags/" + "c" * 40: {
                "tag": TAG,
                "verification": {"verified": True, "payload": "tag payload", "signature": "ssh signature"},
                "object": {"type": "commit", "sha": COMMIT},
            },
            f"releases/tags/{TAG}": {"draft": False, "tag_name": TAG, "assets": assets},
            **changes,
        }

    def check(self, answers, main_check=None, push=COMMIT, checkout=COMMIT):
        def lookup(repository, endpoint, *, pages=False):
            if isinstance(answers[endpoint], Exception):
                raise answers[endpoint]
            return answers[endpoint]

        with (
            mock.patch.object(RELEASE, "api", side_effect=lookup),
            mock.patch.object(RELEASE.release_signature, "tagger_login", return_value="release-admin"),
            mock.patch.object(RELEASE.release_signature, "verify") as verify,
            mock.patch.object(RELEASE.subprocess, "check_output", return_value=checkout + "\n"),
            mock.patch.object(RELEASE.subprocess, "run", side_effect=main_check) as run,
            mock.patch.dict(os.environ, GITHUB_SHA=push),
        ):
            commit = RELEASE.published(REPOSITORY, TAG)
            verify.assert_called_once_with(REPOSITORY, "release-admin", TAG, COMMIT, b"tag payload", b"ssh signature")
            return commit, run

    def test_a_signed_tag_on_checked_main_with_the_exact_public_assets_is_accepted(self):
        commit, run = self.check(self.answers())
        self.assertEqual(commit, COMMIT)
        self.assertEqual(run.call_args[0][0][1:], ["ci/require_main_check.py", COMMIT])

    def test_tag_preflight_binds_the_signature_to_this_tag_checkout_and_push(self):
        answers = self.answers()
        ref = answers[f"git/ref/tags/{TAG}"]["object"]
        signed = answers[f"git/tags/{ref['sha']}"]
        for label, ref_object, tag_object, checkout, push in [
            ("valid", ref, signed, COMMIT, COMMIT),
            ("lightweight", {"type": "commit", "sha": COMMIT}, {}, COMMIT, COMMIT),
            ("unsigned", ref, {**signed, "verification": {"verified": False}}, COMMIT, COMMIT),
            ("different signed name", ref, {**signed, "tag": "v0.1.1"}, COMMIT, COMMIT),
            ("indirect target", ref, {**signed, "object": {"type": "tag", "sha": COMMIT}}, COMMIT, COMMIT),
            ("wrong checkout", ref, signed, "b" * 40, COMMIT),
            ("wrong push", ref, signed, COMMIT, "b" * 40),
        ]:
            with (
                self.subTest(label),
                mock.patch.object(RELEASE.release_signature, "tagger_login", return_value="release-admin"),
                mock.patch.object(RELEASE.release_signature, "verify"),
                mock.patch.object(RELEASE, "api", side_effect=[{"object": ref_object}, tag_object]),
                mock.patch.object(RELEASE.subprocess, "check_output", return_value=checkout + "\n") as git,
                mock.patch.object(RELEASE.subprocess, "run", side_effect=AssertionError("unexpected publication")),
            ):
                if label == "valid":
                    self.assertIn(COMMIT, run_main("verify-tag", TAG, GITHUB_SHA=push))
                    self.assertEqual(git.call_args.args[0], ["git", "rev-parse", "HEAD"])
                else:
                    with self.assertRaises(ValueError):
                        run_main("verify-tag", TAG, GITHUB_SHA=push)

    def test_each_departure_from_a_signed_checked_public_release_is_refused(self):
        release = self.answers()[f"releases/tags/{TAG}"]
        names = release["assets"]
        failed_check = subprocess.CalledProcessError(1, ["require-main-check.py"])
        cases: dict[str, tuple[dict[str, object], subprocess.CalledProcessError | None]] = {
            "lightweight tag": ({f"git/ref/tags/{TAG}": {"object": {"type": "commit", "sha": COMMIT}}}, None),
            "unverified signature": (
                {
                    "git/tags/" + "c" * 40: {
                        "verification": {"verified": False},
                        "object": {"type": "commit", "sha": COMMIT},
                    }
                },
                None,
            ),
            "tag of a tree": (
                {
                    "git/tags/" + "c" * 40: {
                        "verification": {"verified": True},
                        "object": {"type": "tree", "sha": COMMIT},
                    }
                },
                None,
            ),
            "failed main check": ({}, failed_check),
            "missing asset": ({f"releases/tags/{TAG}": {**release, "assets": names[1:]}}, None),
            "extra asset": (
                {f"releases/tags/{TAG}": {**release, "assets": names + [{"name": "extra", "state": "uploaded"}]}},
                None,
            ),
            "unfinished upload": (
                {f"releases/tags/{TAG}": {**release, "assets": [dict(names[0], state="starter"), *names[1:]]}},
                None,
            ),
            "draft release": ({f"releases/tags/{TAG}": {**release, "draft": True}}, None),
            "draft hidden from the tag lookup": (
                {f"releases/tags/{TAG}": subprocess.CalledProcessError(1, ["gh", "api"])},
                None,
            ),
            "release of another tag": ({f"releases/tags/{TAG}": {**release, "tag_name": "v0.2.0"}}, None),
        }
        for label, (changes, main_check) in cases.items():
            with self.subTest(label), self.assertRaises((ValueError, subprocess.SubprocessError)):
                self.check(self.answers(**changes), main_check)

    def test_a_run_that_started_from_another_commit_cannot_publish_the_tag(self):
        for moved in ({"push": "b" * 40}, {"checkout": "b" * 40}):
            with self.subTest(moved), self.assertRaisesRegex(ValueError, "must target the workflow checkout"):
                self.check(self.answers(), **moved)

    def test_publication_writes_the_version_to_the_step_output(self):
        with workdir() as root:
            output = root / "output"
            output.write_text("")
            with mock.patch.object(RELEASE, "published", return_value=COMMIT):
                printed = run_main("published", TAG, GITHUB_OUTPUT=str(output))
            self.assertEqual(output.read_text(), "version=0.1.0\n")
            self.assertIn(COMMIT, printed)


if __name__ == "__main__":
    unittest.main()
