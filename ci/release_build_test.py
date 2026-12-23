"""The release workflow's job graph, attestation scope, and build steps at their boundaries.

Reads release.yml for what each job needs, which events select it, and which job
holds the attestation permissions. A tag push runs every job. A manual dispatch
rehearses the builds and image proofs and publishes nothing. The image context
step verifies the archive checksums against fixture archives, and the shell step
that selects the macOS SDK and the browser steps run against stub tools. This does not reach GitHub runners, registries, or the signing
service. The Zig and Rust packaging checks below it run the real recipes.
"""

import contextlib
import hashlib
import io
import json
import os
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import release_build as BUILD
from workflows import ROOT, jobs, load, on_path, run, selected, step, stub, text, workflow

PACKAGE = load("tools/check/zig_package.py")
WORKFLOW = ".github/workflows/release.yml"
RELEASE = jobs(WORKFLOW)


class ReleaseBuild(unittest.TestCase):
    def test_a_tag_push_releases_and_a_dispatch_only_rehearses(self):
        release = RELEASE["release"]
        self.assertEqual(release["needs"], ["contract", "archives", "attest-archives", "browser-proof", "images"])
        signature = step(RELEASE["contract"], "Verify the pushed tag's signature and commit")
        self.assertEqual(signature["run"], 'python3 ci/github_release.py verify-tag "$GITHUB_REF_NAME"')
        guarded = [
            signature,
            release,
            *RELEASE["attest-archives"]["steps"],
            step(RELEASE["contract"], "Require the tag of this version"),
            step(RELEASE["contract"], "Require this commit's successful check workflow"),
            step(RELEASE["contract"], "Require the version's changelog entry"),
        ]
        for event in ("push", "workflow_dispatch"):
            for ref_type in ("tag", "branch"):
                github = {"event_name": event, "ref_type": ref_type}
                for job_or_step in guarded:
                    with self.subTest(event=event, ref_type=ref_type, name=job_or_step.get("name", "release")):
                        self.assertEqual(selected(job_or_step.get("if"), github), event == "push" and ref_type == "tag")
        for name, needs in (
            ("contract", None),
            ("archives", "contract"),
            ("attest-archives", "archives"),
            ("browser-proof", ["contract", "archives", "attest-archives"]),
            ("images", ["contract", "archives", "attest-archives"]),
        ):
            with self.subTest(job=name):
                job = RELEASE[name]
                self.assertNotIn("if", job)
                self.assertEqual(job.get("needs"), needs)
                self.assertIn("timeout-minutes", job)
        self.assertNotIn("needs", RELEASE["contract"])
        self.assertEqual(
            set(RELEASE), {"contract", "archives", "attest-archives", "browser-proof", "images", "release"}
        )

    def test_triggers_are_a_version_tag_and_a_bare_dispatch(self):
        triggers = workflow(WORKFLOW)["on"]
        self.assertEqual(triggers, {"push": {"tags": ["v*"]}, "workflow_dispatch": None})
        source = text(WORKFLOW)
        self.assertNotIn("actions/cache", source)

    def test_the_archives_are_attested_by_a_job_that_builds_nothing(self):
        attesting = RELEASE["attest-archives"]
        self.assertEqual(attesting["permissions"]["attestations"], "write")
        self.assertEqual(attesting["permissions"]["id-token"], "write")
        download, attest = attesting["steps"]
        self.assertTrue(download["uses"].startswith("actions/download-artifact@"))
        self.assertEqual(download["with"]["pattern"], "archives-*")
        self.assertTrue(attest["uses"].startswith("actions/attest-build-provenance@"))
        self.assertTrue(attest["with"]["subject-path"].startswith(download["with"]["path"] + "/"))
        for found in attesting["steps"]:
            self.assertNotIn("run", found, "the signing job runs no script")
        for name in ("contract", "archives", "browser-proof", "images"):
            with self.subTest(job=name):
                job = RELEASE[name]
                body = json.dumps(job)
                self.assertIn(job["permissions"].get("attestations"), (None, "read"))
                self.assertNotIn("id-token", body)
                self.assertNotIn("write", job["permissions"].values())
                self.assertNotIn("attest", json.dumps(job["steps"]))

    def test_the_archives_are_stored_before_any_proof_runs(self):
        steps = RELEASE["archives"]["steps"]
        labels = [found.get("name") or found.get("uses", "").split("@")[0] for found in steps]
        built = labels.index("Build the release archives")
        self.assertEqual(
            labels[built:],
            [
                "Build the release archives",
                "Build the browser bundle and WebAssembly libraries",
                "actions/upload-artifact",
                "Run the Rooms bot unit tests on macOS",
                "Verify the Zig source package",
            ],
        )
        # No condition: a proof that fails afterward leaves the archives stored.
        self.assertNotIn("if", steps[labels.index("actions/upload-artifact")])
        self.assertNotIn("browser-proof", json.dumps(steps))

    def test_the_browser_proof_reads_the_stored_archives_and_never_packs(self):
        proof = RELEASE["browser-proof"]
        [download] = [
            found for found in proof["steps"] if found.get("uses", "").startswith("actions/download-artifact@")
        ]
        self.assertEqual(download["with"], {"name": "archives-ubuntu-24.04", "path": "zig-out"})
        commands = [found["run"] for found in proof["steps"] if "run" in found]
        self.assertEqual(commands[-1], "python3 ci/release_build.py browser-proof")
        self.assertNotIn("browser-archives", json.dumps(proof))

    def test_images_take_the_archives_of_their_own_run_and_check_them_before_extracting(self):
        images = RELEASE["images"]
        self.assertEqual(run(images, "Extract the verified Linux product"), "python3 ci/release_image.py context")
        labels = [found.get("name") for found in images["steps"]]
        signed = step(images, "Require the product archive's build provenance")
        self.assertLess(labels.index(signed["name"]), labels.index("Extract the verified Linux product"))
        self.assertEqual(signed["if"], "github.event_name == 'push' && github.ref_type == 'tag'")
        self.assertEqual(
            signed["run"],
            "python3 ci/github_release.py signed "
            '"archive-artifact/glowcap-release/glowcap-v$VERSION-$ARCHIVE_ARCH-linux.tar.gz" "$GITHUB_REF_NAME"',
        )
        [download] = [
            found for found in images["steps"] if found.get("uses", "").startswith("actions/download-artifact@")
        ]
        self.assertEqual(download["with"], {"name": "archives-${{ matrix.runner }}", "path": "archive-artifact"})
        self.assertNotIn("run-id", json.dumps(images))
        self.assertNotIn("github-token", json.dumps(images))
        good = b"product"
        for label, content, name, accepted in (
            ("intact", good, "glowcap-v0.1.0-x86_64-linux.tar.gz", True),
            ("wrong digest", b"damaged", "glowcap-v0.1.0-x86_64-linux.tar.gz", False),
            ("other architecture", good, "glowcap-v0.1.0-aarch64-linux.tar.gz", False),
        ):
            with self.subTest(label), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                directory = root / "archive-artifact/glowcap-release"
                directory.mkdir(parents=True)
                with tarfile.open(directory / name, "w:gz") as archive:
                    member = tarfile.TarInfo("bin/glowcap")
                    member.size = len(content)
                    archive.addfile(member, io.BytesIO(content))
                recorded = hashlib.sha256(
                    b"other" if label == "wrong digest" else (directory / name).read_bytes()
                ).hexdigest()
                (directory / "SHA256SUMS").write_text(f"{recorded}  {name}\n")
                result = subprocess.run(
                    [sys.executable, str(ROOT / "ci/release_image.py"), "context"],
                    cwd=root,
                    env=dict(os.environ, VERSION="0.1.0", ARCHIVE_ARCH="x86_64"),
                    capture_output=True,
                    text=True,
                    timeout=30,
                )
                self.assertEqual(result.returncode == 0, accepted, result.stderr)
                self.assertEqual((root / "image-context/bin/glowcap").exists(), accepted)

    def test_every_attestation_precedes_the_public_release_and_the_packages_follow_it(self):
        names = [found.get("name", "") for found in RELEASE["release"]["steps"]]
        public = names.index("Fill the draft release, then make it public")
        attestations = [index for index, name in enumerate(names) if name.startswith("Attest ")]
        self.assertEqual(len(attestations), 4, "the checksums, the image, its bill of materials, and the seal")
        self.assertLess(max(attestations), public)
        self.assertLess(public, names.index("Publish the language packages at the tag"))

    def test_packaging_contracts_run_before_product_compilation(self):
        archives = RELEASE["archives"]
        names = [found.get("name") for found in archives["steps"]]
        before = names.index("Check release packaging contracts")
        self.assertLess(before, names.index("Install the matching browser compiler"))
        self.assertLess(before, names.index("Build the release archives"))
        packaging = step(archives, "Check release packaging contracts")
        self.assertEqual(packaging["run"], "zig build glowcap-package-test --summary all")
        self.assertNotIn("continue-on-error", packaging)

    def test_sidecar_inspection_uses_the_producing_rust_toolchain(self):
        self.assertRegex(text(".devcontainer/image/rust.sh"), r"rustup component add [^\n]*\bllvm-tools\b")
        [rust] = [found for found in RELEASE["archives"]["steps"] if found.get("uses") == "./.github/actions/rust"]
        self.assertIn("llvm-tools", rust["with"]["components"].split())
        added = workflow(".github/actions/rust/action.yml")["runs"]["steps"][1]["run"]
        self.assertIn('rustup component add "${components[@]}"', added)
        with tempfile.TemporaryDirectory(prefix="Rust toolchain ") as temporary:
            host = Path(temporary) / "lib/rustlib/host"
            tool = host / "bin/llvm-nm"
            tool.parent.mkdir(parents=True)
            tool.touch()
            with mock.patch.object(PACKAGE, "run", return_value=str(host / "lib") + "\n") as package_run:
                self.assertEqual(PACKAGE.rust_nm(), str(tool))
                package_run.assert_called_once_with("rustc", "--print", "target-libdir", cwd=ROOT, timeout=30)
                tool.unlink()
                with self.assertRaisesRegex(SystemExit, "rustup component add llvm-tools"):
                    PACKAGE.rust_nm()

    def test_sidecar_export_inspection_remains_exact(self):
        consumer = Path("/consumer with spaces")
        nm = "/Rust toolchain/bin/llvm-nm"
        expected = {"glowcap_iroh_sidecar_new", "glowcap_iroh_sidecar_drop"}
        declarations = "\n".join(f"extern fn {name}(" for name in expected)
        good = (
            "0000 T _glowcap_iroh_sidecar_new\n0000 T _glowcap_iroh_sidecar_drop\n"
            "         U _glowcap_iroh_sidecar_undefined\n0000 T _unrelated\n"
        )
        for symbols, passes in (
            (good, True),
            (good.replace("T _glowcap_iroh_sidecar_drop", "U _glowcap_iroh_sidecar_drop"), False),
            (good + "0000 T _glowcap_iroh_sidecar_extra\n", False),
        ):
            with (
                self.subTest(symbols=symbols),
                mock.patch.object(Path, "read_text", return_value=declarations),
                mock.patch.object(PACKAGE, "run", return_value=symbols) as run,
            ):
                if passes:
                    PACKAGE.sidecar_exports(consumer, "iroh", nm)
                else:
                    with self.assertRaisesRegex(AssertionError, "sidecar exports differ"):
                        PACKAGE.sidecar_exports(consumer, "iroh", nm)
                run.assert_called_once_with(nm, "-g", str(consumer / "zig-out/sidecars.a"), cwd=consumer, timeout=30)

    def test_archives_fetch_through_the_shared_front(self):
        self.assertEqual(run(RELEASE["archives"], "Fetch pinned Zig dependencies"), "python3 ci/gates.py fetch")

    def test_archive_build_selects_the_sdk_only_for_a_macos_target(self):
        self.assertEqual(
            run(RELEASE["archives"], "Build the release archives"),
            'python3 ci/release_build.py archives "$RELEASE_TARGET"',
        )
        self.assertEqual(RELEASE["archives"]["env"]["RELEASE_TARGET"], "${{ matrix.target }}")
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            log = directory / "arguments.json"
            sdk = directory / "SDK with spaces"
            stub(
                directory,
                "zig",
                "#!/usr/bin/env python3\nimport json,os,sys\n"
                'open(os.environ["ARGUMENT_LOG"], "w").write(json.dumps([sys.argv[1:], os.environ.get("SDKROOT")]))\n',
            )
            stub(
                directory,
                "xcrun",
                '#!/bin/bash\n[[ "$*" == "--sdk macosx --show-sdk-path" ]] || exit 2\n'
                '[[ "$SDK_FAIL" == 0 ]] || exit 1\nprintf "%s\\n" "$SDK_PATH"\n',
            )
            for target, failed in [
                ("aarch64-linux-gnu.2.39", False),
                ("aarch64-macos.15.0", False),
                ("x86_64-macos.15.0", True),
            ]:
                with self.subTest(target=target, sdk_failed=failed):
                    log.unlink(missing_ok=True)
                    environment = on_path(
                        directory, SDK_FAIL=str(int(failed)), SDK_PATH=str(sdk), ARGUMENT_LOG=str(log)
                    )
                    environment.pop("SDKROOT", None)
                    with (
                        mock.patch.dict(os.environ, environment, clear=True),
                        contextlib.redirect_stderr(io.StringIO()),
                    ):
                        status = BUILD.main(["archives", target])
                    self.assertEqual(status == 0, not failed)
                    if failed:
                        self.assertFalse(log.exists(), "no build runs without its SDK")
                        continue
                    expected = [
                        "build",
                        "-Doptimize=safe",
                        "c-sdk-pack",
                        "glowcap-pack",
                        "-Dcpu=baseline",
                        "-Dtarget=" + target,
                    ]
                    self.assertEqual(json.loads(log.read_text()), [expected, str(sdk) if "macos" in target else None])

    def test_the_browser_steps_take_their_versions_from_their_owners(self):
        archives = RELEASE["archives"]
        self.assertEqual(
            run(archives, "Install the matching browser compiler"), "python3 ci/release_build.py browser-compiler"
        )
        self.assertEqual(
            run(archives, "Build the browser bundle and WebAssembly libraries"),
            "python3 ci/release_build.py browser-archives",
        )
        self.assertEqual(
            run(RELEASE["browser-proof"], "Prove the stored browser bundle and WebAssembly libraries"),
            "python3 ci/release_build.py browser-proof",
        )
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            log = directory / "calls"
            for name in ("rustup", "cargo", "npx", "zig"):
                stub(directory, name, f'#!/bin/bash\nprintf "%s\\n" "{name} $*" >> "$CALL_LOG"\n')
            with mock.patch.dict(os.environ, on_path(directory, CALL_LOG=str(log)), clear=True):
                self.assertEqual(BUILD.main(["browser-compiler"]), 0)
                self.assertEqual(BUILD.main(["browser-archives"]), 0)
                self.assertEqual(BUILD.main(["browser-proof"]), 0)
            wasm_bindgen = subprocess.run(
                [sys.executable, ".devcontainer/image/rooms-toolchain-version.py"],
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=20,
                check=True,
            ).stdout.strip()
            self.assertEqual(
                log.read_text().splitlines(),
                [
                    "rustup target add wasm32-unknown-unknown",
                    f"cargo install wasm-bindgen-cli --version {wasm_bindgen} --locked",
                    "zig build portable-pack",
                    f"npx --yes playwright@{BUILD.pin('PLAYWRIGHT_VERSION')} install --with-deps chromium",
                    "zig build portable-package-proof",
                ],
            )

    def test_a_failed_command_fails_with_its_status(self):
        with tempfile.TemporaryDirectory() as temporary:
            stub(temporary, "rustup", "#!/bin/bash\nexit 3\n")
            stderr = io.StringIO()
            with mock.patch.dict(os.environ, on_path(temporary), clear=True), contextlib.redirect_stderr(stderr):
                self.assertEqual(BUILD.main(["browser-compiler"]), 3)
            self.assertIn("release-build: rustup exited 3", stderr.getvalue())
        with self.assertRaisesRegex(ValueError, "declares no GLOWCAP_NO_SUCH_PIN"):
            BUILD.pin("GLOWCAP_NO_SUCH_PIN")
