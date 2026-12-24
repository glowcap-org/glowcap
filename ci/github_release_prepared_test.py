"""A release retry restores one complete generation before resuming its draft.

The release workflow owns the immutable same-run artifact. These fixtures hold
the bytes, identity, and refusal boundaries around its upload and restoration;
they do not contact Actions, the attestation service, or a package registry.
A stub gh answers for the seal's provenance.
"""

import hashlib
import json
import os
import shutil
import unittest
from unittest import mock

import github_release as RELEASE
from github_release_test import COMMIT, MARKER, REPOSITORY, TAG, build_artifacts, run_main, workdir
from workflows import jobs, selected, step, stub

GH = """#!/usr/bin/env python3
import json, os, sys
with open(os.environ['GH_LOG'], 'a') as log:
    log.write(json.dumps(sys.argv[1:]) + '\\n')
sys.exit(int(os.environ['GH_VERIFIES']))
"""


def signer(root, *, verifies=True):
    """The environment in which gh reports whether the seal's provenance verifies."""
    stub(root / "bin", "gh", GH)
    # Only these: a runner's own GITHUB_* values would replace the run under test.
    return {
        "PATH": f"{root / 'bin'}{os.pathsep}{os.environ['PATH']}",
        "GH_LOG": str(root / "gh.log"),
        "GH_VERIFIES": "0" if verifies else "1",
    }


class Prepared(unittest.TestCase):
    def setUp(self):
        signed = mock.patch.object(RELEASE, "require_signed")
        signed.start()
        self.addCleanup(signed.stop)

    def generation(self, root):
        build_artifacts(root / "artifacts")
        run_main("assemble", "artifacts", TAG)
        for name in RELEASE.inventory(TAG):
            path = RELEASE.ASSETS / name
            if not path.exists():
                path.write_text('{"evidence": "first attempt"}\n')
        RELEASE.NOTES.write_text(f"Release notes\n{MARKER}\n")
        run_main("seal-prepared", TAG)
        return {
            path: path.read_bytes()
            for path in (*RELEASE.ASSETS.iterdir(), RELEASE.FACTS, RELEASE.NOTES, RELEASE.PREPARED)
        }

    def test_partial_upload_resumes_with_saved_evidence_when_new_attestations_exist(self):
        with workdir() as root:
            saved = self.generation(root)
            uploaded = ["SHA256SUMS", "SHA256SUMS.sigstore.json", f"glowcap-rooms-{TAG}.spdx.json"]
            draft = {
                "draft": True,
                "body": MARKER,
                "assets": [
                    {
                        "name": name,
                        "state": "uploaded",
                        "digest": "sha256:" + hashlib.sha256(saved[RELEASE.ASSETS / name]).hexdigest(),
                    }
                    for name in uploaded
                ],
            }
            # Regeneration would change both provenance and the scanner's SBOM.
            for name in uploaded[1:]:
                (RELEASE.ASSETS / name).write_text('{"evidence": "second attempt"}\n')
            with self.assertRaisesRegex(ValueError, "bytes differ from its seal"):
                run_main("verify-prepared", TAG)
            with mock.patch.object(RELEASE, "release_for", return_value=draft):
                with self.assertRaisesRegex(ValueError, "existing draft asset differs"):
                    RELEASE.draft_state(REPOSITORY, TAG, "123")
                # download-artifact restores the saved generation into a fresh job.
                shutil.rmtree(RELEASE.ASSETS)
                for path, contents in saved.items():
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_bytes(contents)
                run_main("verify-prepared", TAG)
                state = RELEASE.draft_state(REPOSITORY, TAG, "123")
            self.assertTrue(state["draft_exists"])
            self.assertEqual(state["missing_assets"], sorted(set(RELEASE.inventory(TAG)) - set(uploaded)))
            bundle = RELEASE.ASSETS / "SHA256SUMS.sigstore.json"
            self.assertEqual(bundle.read_bytes(), saved[bundle])

    def test_changed_product_bytes_are_refused_before_draft_effects(self):
        with workdir() as root:
            self.generation(root)
            product = RELEASE.ASSETS / RELEASE.archive_name(TAG, "aarch64-linux", "product")
            product.write_bytes(b"changed product")
            with self.assertRaisesRegex(ValueError, "checksum mismatch"):
                run_main("verify-prepared", TAG)

    def test_only_this_runs_complete_identical_public_release_can_resume_dispatch(self):
        with workdir() as root:
            self.generation(root)
            released = {
                "draft": False,
                "body": MARKER,
                "assets": [
                    {"name": name, "state": "uploaded", "digest": "sha256:" + RELEASE.digest_of(RELEASE.ASSETS / name)}
                    for name in RELEASE.inventory(TAG)
                ],
            }
            with mock.patch.object(RELEASE, "release_for", return_value=released):
                # The complete-draft check keeps refusing published releases.
                with self.assertRaisesRegex(ValueError, "existing release is published"):
                    RELEASE.draft_state(REPOSITORY, TAG, "123", complete=True)
                state = RELEASE.draft_state(REPOSITORY, TAG, "123", allow_published=True)
                self.assertEqual(state, {"draft_exists": False, "missing_assets": [], "published": True})
            for changed in (
                {**released, "body": RELEASE.run_marker("124")},
                {**released, "assets": released["assets"][:-1]},
                {**released, "assets": [{**asset, "digest": "sha256:" + "0" * 64} for asset in released["assets"]]},
            ):
                with self.subTest(changed), mock.patch.object(RELEASE, "release_for", return_value=changed):
                    with self.assertRaises(ValueError):
                        RELEASE.draft_state(REPOSITORY, TAG, "123", allow_published=True)

    def test_identity_inventory_and_saved_notes_are_required(self):
        for key, replacement in (
            ("repository", "https://github.com/other/repository"),
            ("tag", "v0.1.1"),
            ("version", "0.1.1"),
            ("commit", "b" * 40),
            ("run", f"https://github.com/{REPOSITORY}/actions/runs/124"),
        ):
            with self.subTest(key), workdir() as root:
                self.generation(root)
                facts = json.loads(RELEASE.FACTS.read_text())
                facts[key] = replacement
                RELEASE.FACTS.write_text(json.dumps(facts))
                with self.assertRaisesRegex(ValueError, f"prepared release {key} differs"):
                    run_main("verify-prepared", TAG)
        for path in (RELEASE.NOTES, RELEASE.ASSETS / "SHA256SUMS.sigstore.json", RELEASE.PREPARED):
            with self.subTest(path), workdir() as root:
                self.generation(root)
                path.unlink()
                with self.assertRaises(ValueError):
                    run_main("verify-prepared", TAG)

    def test_a_generation_this_workflow_did_not_sign_is_refused(self):
        with workdir() as root:
            self.generation(root)
            mock.patch.stopall()
            with self.assertRaisesRegex(ValueError, "not signed by this workflow at this tag"):
                run_main("verify-prepared", TAG, **signer(root, verifies=False))
            (root / "gh.log").unlink()
            run_main("verify-prepared", TAG, **signer(root))
            self.assertEqual(
                [json.loads(line) for line in (root / "gh.log").read_text().splitlines()],
                [
                    [
                        "attestation",
                        "verify",
                        str(RELEASE.PREPARED),
                        "--repo",
                        REPOSITORY,
                        "--signer-workflow",
                        f"{REPOSITORY}/.github/workflows/release.yml",
                        "--source-ref",
                        f"refs/tags/{TAG}",
                        "--source-digest",
                        COMMIT,
                        "--predicate-type",
                        RELEASE.SEAL,
                    ]
                ],
            )

    def test_a_restored_generation_brings_only_its_named_files(self):
        with workdir() as root:
            saved = self.generation(root)
            restored = root / "restored"
            restored.mkdir()
            RELEASE.ASSETS.rename(restored / RELEASE.ASSETS)
            RELEASE.PREPARED.parent.rename(restored / RELEASE.PREPARED.parent)
            (restored / "ci").mkdir()
            (restored / "ci/github_release.py").write_text("raise SystemExit(0)\n")
            run_main("restore-prepared", "restored")
            self.assertFalse((root / "ci").exists())
            self.assertEqual({path: path.read_bytes() for path in saved}, saved)
            run_main("verify-prepared", TAG)
            with self.assertRaisesRegex(ValueError, "already in place"):
                run_main("restore-prepared", "restored")

    def test_a_restored_generation_missing_a_named_file_is_refused(self):
        for missing in (RELEASE.ASSETS, RELEASE.FACTS, RELEASE.NOTES, RELEASE.PREPARED):
            with self.subTest(missing), workdir() as root:
                self.generation(root)
                restored = root / "restored"
                restored.mkdir()
                RELEASE.ASSETS.rename(restored / RELEASE.ASSETS)
                RELEASE.PREPARED.parent.rename(restored / RELEASE.PREPARED.parent)
                gone = restored / missing
                shutil.rmtree(gone) if gone.is_dir() else gone.unlink()
                with self.assertRaisesRegex(ValueError, "restored release"):
                    run_main("restore-prepared", "restored")

    def test_a_sealed_generation_cannot_be_overwritten(self):
        with workdir() as root:
            saved = self.generation(root)
            with self.assertRaises(FileExistsError):
                run_main("seal-prepared", TAG)
            self.assertEqual(RELEASE.PREPARED.read_bytes(), saved[RELEASE.PREPARED])

    def test_only_a_live_artifact_of_this_run_is_selected(self):
        artifact = {"name": RELEASE.PREPARED_ARTIFACT, "id": 42, "expired": False}
        with (
            workdir() as root,
            mock.patch.object(RELEASE, "api", return_value=[{"artifacts": []}, {"artifacts": [artifact]}]) as api,
            mock.patch.object(RELEASE, "release_for") as release,
        ):
            output = root / "output"
            run_main("prepared-state", TAG, GITHUB_OUTPUT=str(output))
            self.assertEqual(output.read_text(), "artifact_id=42\n")
            api.assert_called_once_with(REPOSITORY, "actions/runs/123/artifacts?per_page=100", pages=True)
            release.assert_not_called()
        for artifacts in ([{**artifact, "expired": True}], [artifact, artifact]):
            with self.subTest(artifacts), mock.patch.object(RELEASE, "api", return_value=[{"artifacts": artifacts}]):
                with self.assertRaises(ValueError):
                    RELEASE.prepared_state(REPOSITORY, TAG, "123")

    def test_missing_artifact_allows_only_a_release_without_prior_draft_effects(self):
        with mock.patch.object(RELEASE, "api", return_value=[{"artifacts": []}]):
            with mock.patch.object(RELEASE, "release_for", return_value=None):
                self.assertEqual(RELEASE.prepared_state(REPOSITORY, TAG, "123"), "")
            for existing in ({"draft": True}, {"draft": False}):
                with self.subTest(existing), mock.patch.object(RELEASE, "release_for", return_value=existing):
                    with self.assertRaisesRegex(ValueError, "prepared artifact is missing"):
                        RELEASE.prepared_state(REPOSITORY, TAG, "123")


class PreparedWorkflow(unittest.TestCase):
    def test_restore_bypasses_every_preparation_effect_and_verifies_before_resuming(self):
        release = jobs(".github/workflows/release.yml")["release"]
        steps = release["steps"]
        names = [entry.get("name", "") for entry in steps]
        start = names.index("Download the build artifacts for preparation")
        save = names.index("Save this run's prepared release")
        attest = step(release, "Attest the sealed release generation")
        self.assertTrue(attest["uses"].startswith("actions/attest@"))
        self.assertEqual(
            attest["with"],
            {
                "subject-path": str(RELEASE.PREPARED),
                "predicate-type": RELEASE.SEAL,
                "predicate-path": str(RELEASE.PREPARED),
            },
        )
        self.assertLess(names.index("Seal the prepared release"), names.index(attest["name"]))
        self.assertLess(names.index(attest["name"]), save)
        verify = names.index("Verify the saved release generation")
        fill = names.index("Fill the draft release, then make it public")
        self.assertLess(names.index("Find this run's prepared release"), start)
        self.assertLess(save, verify)
        self.assertLess(verify, fill)
        for artifact_id in ("", "42"):
            context = {"steps": {"prepared": {"outputs": {"artifact_id": artifact_id}}}}
            for entry in steps[start : save + 1]:
                with self.subTest(artifact_id=artifact_id, step=entry.get("name")):
                    self.assertEqual(selected(entry.get("if"), context=context), not artifact_id)
            restore = step(release, "Restore this run's prepared release")
            self.assertEqual(selected(restore["if"], context=context), bool(artifact_id))
            for name in ("Verify the saved release generation", "Fill the draft release, then make it public"):
                self.assertTrue(selected(step(release, name).get("if"), context=context))
        restore = step(release, "Restore this run's prepared release")
        self.assertEqual(
            restore["with"],
            {"artifact-ids": "${{ steps.prepared.outputs.artifact_id }}", "merge-multiple": True, "path": "restored"},
        )
        take = names.index("Take the restored release's own files")
        self.assertEqual(take, names.index(restore["name"]) + 1)
        self.assertEqual(steps[take]["if"], restore["if"])
        self.assertEqual(steps[take]["run"], "python3 ci/github_release.py restore-prepared restored")
        upload = step(release, "Save this run's prepared release")["with"]
        self.assertEqual(upload["name"], RELEASE.PREPARED_ARTIFACT)
        self.assertIs(upload["overwrite"], False)
        self.assertEqual(upload["if-no-files-found"], "error")
        self.assertEqual(
            upload["path"].splitlines(),
            ["release-assets/", str(RELEASE.FACTS), str(RELEASE.NOTES), str(RELEASE.PREPARED)],
        )


if __name__ == "__main__":
    unittest.main()
