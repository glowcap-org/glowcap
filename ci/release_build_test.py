"""The release workflow's job graph, attestation scope, and build steps at their boundaries.

Reads release.yml for what each job needs, which events select it, and which job
holds the attestation permissions. A tag push runs every job. A manual dispatch
rehearses the builds and image proofs and publishes nothing. The image context
step verifies the archive checksums against fixture archives, and the shell step
that selects the macOS SDK and the browser steps run against stub tools. This does not reach GitHub runners, registries, or the signing
service. The Zig and Rust packaging checks below it run the real recipes.
"""

import contextlib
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
            step(RELEASE["attest-archives"], "Attest the archives' build provenance"),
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
            ("browser-proof", ["contract", "archives"]),
            ("images", ["contract", "archives"]),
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
        checkout, download, check, attest = attesting["steps"]
        self.assertTrue(checkout["uses"].startswith("actions/checkout@"))
        self.assertEqual(checkout["with"], {"persist-credentials": False})
        self.assertTrue(attest["uses"].startswith("actions/attest-build-provenance@"))
        self.assertEqual(attest["with"], {"subject-path": download["with"]["path"] + "/**/*.tar.gz"})
        # Its one script is the check, which reads the standard library alone.
        self.assertEqual([found["run"] for found in attesting["steps"] if "run" in found], [check["run"]])
        imports = [line.split()[1] for line in text("ci/release_build.py").splitlines() if line.startswith("import ")]
        self.assertEqual(set(imports) - set(sys.stdlib_module_names), set())
        self.assertNotIn("\nfrom ", text("ci/release_build.py").replace("\nfrom pathlib import Path", ""))
        for name in ("contract", "archives", "browser-proof", "images"):
            with self.subTest(job=name):
                job = RELEASE[name]
                body = json.dumps(job)
                self.assertNotIn("attestations", job["permissions"])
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
                "Report the archives this leg stores",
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
        commands = [found["run"] for found in proof["steps"] if "run" in found]
        self.assertEqual(commands[-1], "python3 ci/release_build.py browser-proof")
        self.assertNotIn("browser-archives", json.dumps(proof))

    def test_every_reader_of_the_stored_archives_checks_them_against_their_legs_report(self):
        archives = RELEASE["archives"]
        runners = [leg["runner"] for leg in archives["strategy"]["matrix"]["include"]]
        self.assertEqual(
            archives["outputs"],
            {name: f"${{{{ steps.stored.outputs.{name} }}}}" for name in map(BUILD.output_name, runners)},
        )
        self.assertEqual(step(archives, "Report the archives this leg stores")["id"], "stored")
        self.assertEqual(
            run(archives, "Report the archives this leg stores"), 'python3 ci/release_build.py report "$RELEASE_RUNNER"'
        )
        self.assertEqual(archives["env"]["RELEASE_RUNNER"], "${{ matrix.runner }}")
        [upload] = [
            found for found in archives["steps"] if found.get("uses", "").startswith("actions/upload-artifact@")
        ]
        self.assertEqual(upload["with"]["path"].split(), [f"zig-out/{pattern}" for pattern in BUILD.STORED])
        reported = "${{ toJSON(needs.archives.outputs) }}"
        for name, label, command, download in (
            (
                "attest-archives",
                "Require the archives this leg reported",
                'python3 ci/release_build.py stored archives "$RELEASE_RUNNER"',
                {"name": "archives-${{ matrix.runner }}", "path": "archives"},
            ),
            (
                "browser-proof",
                "Require the archives the Linux leg reported",
                "python3 ci/release_build.py stored zig-out ubuntu-24.04",
                {"name": "archives-ubuntu-24.04", "path": "zig-out"},
            ),
            (
                "images",
                "Require the archives this platform's leg reported",
                'python3 ci/release_build.py stored archive-artifact "$RELEASE_RUNNER"',
                {"name": "archives-${{ matrix.runner }}", "path": "archive-artifact"},
            ),
        ):
            with self.subTest(job=name):
                job = RELEASE[name]
                labels = [found.get("name") or found.get("uses", "").split("@")[0] for found in job["steps"]]
                check = step(job, label)
                # The check follows the download with nothing between, and no event skips it.
                at = labels.index(label)
                self.assertTrue(job["steps"][at - 1]["uses"].startswith("actions/download-artifact@"))
                self.assertEqual(job["steps"][at - 1]["with"], download)
                self.assertNotIn("if", check)
                self.assertNotIn("if", job["steps"][at - 1])
                self.assertEqual(check["run"], command)
                self.assertEqual(check["env"]["STORED"], reported)
                self.assertNotIn("run-id", json.dumps(job))
                self.assertNotIn("github-token", json.dumps(job))
        images = step(RELEASE["images"], "Require the archives this platform's leg reported")
        self.assertEqual(images["env"]["RELEASE_RUNNER"], "${{ matrix.runner }}")
        attesting = RELEASE["attest-archives"]
        self.assertEqual(attesting["strategy"]["matrix"], {"runner": runners})
        self.assertEqual(
            step(attesting, "Require the archives this leg reported")["env"]["RELEASE_RUNNER"], "${{ matrix.runner }}"
        )
        self.assertEqual(
            run(RELEASE["images"], "Extract the verified Linux product"), "python3 ci/release_image.py context"
        )

    def test_a_stored_artifact_is_accepted_only_as_its_leg_reported_it(self):
        def invoke(root, *arguments, **environment):
            return subprocess.run(
                [sys.executable, str(ROOT / "ci/release_build.py"), *arguments],
                cwd=root,
                env=dict(os.environ, **environment),
                capture_output=True,
                text=True,
                timeout=30,
            )

        def leg(root, runner):
            directory = root / f"archives/archives-{runner}/glowcap-release"
            directory.mkdir(parents=True)
            (directory / "glowcap-v0.1.0-x86_64-linux.tar.gz").write_bytes(runner.encode())
            (directory / "SHA256SUMS").write_text("recorded\n")
            files = [path for path in directory.parent.rglob("*") if path.is_file()]
            return BUILD.digest_of(directory.parent, files)

        runners = ("ubuntu-24.04", "macos-15-intel")
        for label, damage, runner, accepted in (
            ("intact", lambda root: None, "ubuntu-24.04", True),
            (
                "changed bytes",
                lambda root: (root / "glowcap-release/glowcap-v0.1.0-x86_64-linux.tar.gz").write_bytes(b"other"),
                "ubuntu-24.04",
                False,
            ),
            (
                "nested decoy",
                lambda root: (
                    (root / "decoy").mkdir(),
                    (root / "decoy/glowcap-v0.1.0-x86_64-linux.tar.gz").write_bytes(b"decoy"),
                ),
                "ubuntu-24.04",
                False,
            ),
            ("missing file", lambda root: (root / "glowcap-release/SHA256SUMS").unlink(), "ubuntu-24.04", False),
            ("another leg's artifact", lambda root: None, "macos-15", False),
        ):
            with self.subTest(label), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                reported = {BUILD.output_name(name): leg(root, name) for name in runners}
                damage(root / "archives/archives-ubuntu-24.04")
                result = invoke(
                    root,
                    "stored",
                    "archives/archives-ubuntu-24.04",
                    runner,
                    STORED=json.dumps({**reported, "macos_15": ""}),
                )
                self.assertEqual(result.returncode == 0, accepted, result.stderr)
        with tempfile.TemporaryDirectory() as temp, mock.patch.object(BUILD, "ROOT", Path(temp)):
            root = Path(temp)
            with mock.patch.dict(os.environ, GITHUB_OUTPUT=str(root / "output")), self.assertRaises(ValueError):
                BUILD.report("ubuntu-24.04")
            for name in ("release", "glowcap-release", "scratch"):
                (root / "zig-out" / name).mkdir(parents=True)
                (root / "zig-out" / name / "product.tar.gz").write_bytes(name.encode())
            (root / "zig-out/release/SHA256SUMS").write_text("recorded\n")
            with mock.patch.dict(os.environ, GITHUB_OUTPUT=str(root / "output")):
                BUILD.report("ubuntu-24.04")
            stored = [root / "zig-out" / name for name in ("release/product.tar.gz", "release/SHA256SUMS")]
            stored.append(root / "zig-out/glowcap-release/product.tar.gz")
            self.assertEqual(
                (root / "output").read_text(), f"ubuntu_24_04={BUILD.digest_of(root / 'zig-out', stored)}\n"
            )

    def test_the_image_context_is_the_checked_artifacts_own_product(self):
        for label, directory, accepted in (
            ("the leg's product", "glowcap-release", True),
            ("a product elsewhere in the artifact", "decoy", False),
        ):
            with self.subTest(label), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                (root / "archive-artifact" / directory).mkdir(parents=True)
                name = root / "archive-artifact" / directory / "glowcap-v0.1.0-x86_64-linux.tar.gz"
                with tarfile.open(name, "w:gz") as archive:
                    member = tarfile.TarInfo("bin/glowcap")
                    member.size = 7
                    archive.addfile(member, io.BytesIO(b"product"))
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
