"""The release workflow's job graph, attestation scope, and build steps at their boundaries.

Reads release.yml for what each job needs, which events select it, and which job
holds the attestation permissions. A tag push runs every job. A manual dispatch
rehearses the builds and image proofs and publishes nothing. Each job that reads
a stored artifact checks it against its host's report, and the shell step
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
HOST_WORKFLOW = ".github/workflows/release-host.yml"
RELEASE = jobs(WORKFLOW)
HOST = jobs(HOST_WORKFLOW)
# The host jobs, each one call of release-host.yml, by job name.
HOSTS = {name: job for name, job in RELEASE.items() if "uses" in job}
NEEDS = "${{ toJSON(needs) }}"


class ReleaseBuild(unittest.TestCase):
    def test_a_tag_push_releases_and_a_dispatch_only_rehearses(self):
        release = RELEASE["release"]
        self.assertEqual(release["needs"], ["contract", *HOSTS, "attest-archives", "browser-proof", "image-sbom"])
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
            *((host, "contract") for host in HOSTS),
            ("attest-archives", list(HOSTS)),
            ("browser-proof", ["contract", "ubuntu_24_04"]),
            ("image-sbom", ["contract", "ubuntu_24_04"]),
        ):
            with self.subTest(job=name):
                job = RELEASE[name]
                self.assertNotIn("if", job)
                self.assertEqual(job.get("needs"), needs)
        self.assertNotIn("needs", RELEASE["contract"])
        self.assertEqual(
            set(RELEASE), {"contract", *HOSTS, "attest-archives", "browser-proof", "image-sbom", "release"}
        )
        # A job that calls a workflow takes no deadline of its own, so the called jobs hold them.
        for job in (*HOST.values(), *(job for name, job in RELEASE.items() if name not in HOSTS)):
            self.assertIn("timeout-minutes", job)
        self.assertEqual(list(HOST), ["archives", "image"])
        self.assertNotIn("if", HOST["archives"])
        self.assertEqual(HOST["image"]["needs"], "archives")
        self.assertEqual(HOST["image"]["if"], "inputs.image_arch != ''")

    def test_each_host_is_its_own_call_so_no_other_host_can_write_its_report(self):
        called = workflow(HOST_WORKFLOW)["on"]["workflow_call"]
        self.assertEqual(workflow(HOST_WORKFLOW)["permissions"], {"contents": "read"})
        self.assertEqual(
            {name: output["value"] for name, output in called["outputs"].items()},
            {"archives": "${{ jobs.archives.outputs.archives }}", "image": "${{ jobs.image.outputs.image }}"},
        )
        self.assertEqual(HOST["archives"]["outputs"], {"archives": "${{ steps.stored.outputs.archives }}"})
        self.assertEqual(HOST["image"]["outputs"], {"image": "${{ steps.build.outputs.image }}"})
        # One job per host and no matrix: legs of a matrix share one set of outputs.
        self.assertEqual(len(HOSTS), 4)
        for job in (*HOSTS.values(), *HOST.values()):
            self.assertNotIn("strategy", job)
        self.assertNotIn("matrix.", text(HOST_WORKFLOW))
        platforms = {}
        for name, job in HOSTS.items():
            with self.subTest(host=name):
                given = job["with"]
                self.assertEqual(name, BUILD.host_job(given["runner"]))
                self.assertEqual(job["uses"], "./" + HOST_WORKFLOW)
                self.assertEqual(job["permissions"], {"contents": "read"})
                self.assertEqual(given["version"], "${{ needs.contract.outputs.version }}")
                self.assertLessEqual(set(given), set(called["inputs"]))
                # A Linux host names both halves of its image platform, and no other host names either.
                linux = "linux" in given["target"]
                self.assertEqual("image_arch" in given, linux)
                self.assertEqual("archive_arch" in given, linux)
                if linux:
                    self.assertTrue(given["target"].startswith(given["archive_arch"] + "-linux"))
                    platforms[given["image_arch"]] = name
        self.assertEqual(
            step(RELEASE["release"], "Publish the versioned multi-platform Rooms image")["env"],
            {
                f"IMAGE_SHA256_{arch.upper()}": f"${{{{ needs.{host}.outputs.image }}}}"
                for arch, host in sorted(platforms.items())
            },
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
        building = {"contract": RELEASE["contract"], "browser-proof": RELEASE["browser-proof"], **HOSTS, **HOST}
        for name, job in building.items():
            with self.subTest(job=name):
                body = json.dumps(job)
                self.assertNotIn("attestations", job["permissions"])
                self.assertNotIn("id-token", body)
                self.assertNotIn("write", job["permissions"].values())
                self.assertNotIn("attest", json.dumps(job.get("steps", [])))

    def test_the_archives_are_stored_before_the_checks_that_follow_their_build(self):
        steps = HOST["archives"]["steps"]
        labels = [found.get("name") or found.get("uses", "").split("@")[0] for found in steps]
        built = labels.index("Build the release archives")
        self.assertEqual(
            labels[built:],
            [
                "Build the release archives",
                "Build the browser bundle and WebAssembly libraries",
                "Report the archives this host stores",
                "actions/upload-artifact",
                "Run the Rooms bot unit tests on macOS",
                "Verify the Zig source package",
            ],
        )
        # No condition: a check that fails afterward leaves the archives stored.
        self.assertNotIn("if", steps[labels.index("actions/upload-artifact")])
        self.assertNotIn("browser-proof", json.dumps(steps))

    def test_the_browser_proof_reads_the_stored_archives_and_never_packs(self):
        proof = RELEASE["browser-proof"]
        commands = [found["run"] for found in proof["steps"] if "run" in found]
        self.assertEqual(commands[-1], "python3 ci/release_build.py browser-proof")
        self.assertNotIn("browser-archives", json.dumps(proof))

    def test_every_reader_of_the_stored_archives_checks_them_against_their_hosts_report(self):
        archives = HOST["archives"]
        self.assertEqual(step(archives, "Report the archives this host stores")["id"], "stored")
        self.assertEqual(run(archives, "Report the archives this host stores"), "python3 ci/release_build.py report")
        [upload] = [
            found for found in archives["steps"] if found.get("uses", "").startswith("actions/upload-artifact@")
        ]
        self.assertEqual(upload["with"]["name"], "archives-${{ inputs.runner }}")
        self.assertEqual(upload["with"]["path"].split(), [f"zig-out/{pattern}" for pattern in BUILD.STORED])
        checks = {
            "attest-archives": (
                RELEASE["attest-archives"],
                "Require the archives this host reported",
                'python3 ci/release_build.py stored archives "$HOST"',
                {"name": "archives-${{ matrix.runner }}", "path": "archives"},
            ),
            "browser-proof": (
                RELEASE["browser-proof"],
                "Require the archives the Linux host reported",
                "python3 ci/release_build.py stored zig-out ubuntu_24_04",
                {"name": "archives-ubuntu-24.04", "path": "zig-out"},
            ),
            "image": (
                HOST["image"],
                "Require the archives this host reported",
                "python3 ci/release_build.py stored archive-artifact archives",
                {"name": "archives-${{ inputs.runner }}", "path": "archive-artifact"},
            ),
            "release": (
                RELEASE["release"],
                "Require the archives every host reported",
                "python3 ci/release_build.py stored-hosts artifacts",
                {"pattern": "archives-*", "merge-multiple": False, "path": "artifacts"},
            ),
        }
        # Every job that downloads an artifact of the run is held here, so a new reader cannot skip the check.
        # The release job's restore reads a generation its own seal holds, and the scan job reads an image.
        downloading = {
            name
            for name, job in {**RELEASE, **HOST}.items()
            for found in job.get("steps", ())
            if found.get("uses", "").startswith("actions/download-artifact@")
            and found.get("name") != "Restore this run's prepared release"
        }
        self.assertEqual(downloading, {*checks, "image-sbom"})
        # An artifact's name becomes a directory under the download path, so no step takes the whole run.
        for job in {**RELEASE, **HOST}.values():
            for found in job.get("steps", ()):
                if found.get("uses", "").startswith("actions/download-artifact@"):
                    self.assertTrue({"name", "pattern", "artifact-ids"} & set(found["with"]), found)
        for name, (job, label, command, download) in checks.items():
            with self.subTest(job=name):
                labels = [found.get("name") or found.get("uses", "").split("@")[0] for found in job["steps"]]
                check = step(job, label)
                # The check follows the download with nothing between, on the same condition.
                at = labels.index(label)
                self.assertTrue(job["steps"][at - 1]["uses"].startswith("actions/download-artifact@"))
                self.assertEqual(job["steps"][at - 1]["with"], download)
                self.assertEqual(check.get("if"), job["steps"][at - 1].get("if"))
                self.assertEqual(check["run"], command)
                self.assertEqual(check["env"]["STORED"], NEEDS)
                self.assertNotIn("run-id", json.dumps(job))
                self.assertNotIn("github-token", json.dumps(job))
        attesting = RELEASE["attest-archives"]
        self.assertEqual(
            attesting["strategy"]["matrix"],
            {"include": [{"runner": job["with"]["runner"], "host": name} for name, job in HOSTS.items()]},
        )
        self.assertEqual(
            step(attesting, "Require the archives this host reported")["env"]["HOST"], "${{ matrix.host }}"
        )
        for name in ("attest-archives", "browser-proof", "image"):
            self.assertNotIn("if", step(*checks[name][:2]))
        self.assertEqual(
            run(HOST["image"], "Extract the verified Linux product"), "python3 ci/release_image.py context"
        )

    def test_a_stored_artifact_is_accepted_only_as_its_host_reported_it(self):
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

        def needs(reported):
            return json.dumps({job: {"result": "success", "outputs": outputs} for job, outputs in reported.items()})

        runners = ("ubuntu-24.04", "macos-15-intel")
        undamaged = ("intact", "another host's report", "a job that reported nothing")
        for label, damage, job, accepted in (
            ("intact", lambda root: None, "ubuntu_24_04", True),
            (
                "changed bytes",
                lambda root: (root / "glowcap-release/glowcap-v0.1.0-x86_64-linux.tar.gz").write_bytes(b"other"),
                "ubuntu_24_04",
                False,
            ),
            (
                "nested decoy",
                lambda root: (
                    (root / "decoy").mkdir(),
                    (root / "decoy/glowcap-v0.1.0-x86_64-linux.tar.gz").write_bytes(b"decoy"),
                ),
                "ubuntu_24_04",
                False,
            ),
            ("missing file", lambda root: (root / "glowcap-release/SHA256SUMS").unlink(), "ubuntu_24_04", False),
            ("another host's report", lambda root: None, "macos_15_intel", False),
            ("a job that reported nothing", lambda root: None, "contract", False),
        ):
            with self.subTest(label), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                reported = {BUILD.host_job(name): {"archives": leg(root, name)} for name in runners}
                damage(root / "archives/archives-ubuntu-24.04")
                stored = needs({**reported, "contract": {"version": "0.1.0"}})
                result = invoke(root, "stored", "archives/archives-ubuntu-24.04", job, STORED=stored)
                self.assertEqual(result.returncode == 0, accepted, result.stderr)
                # A download of the whole run is held host by host, whichever job is asked about.
                whole = invoke(root, "stored-hosts", "archives", STORED=stored)
                self.assertEqual(whole.returncode == 0, label in undamaged, whole.stderr)
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            reported = {BUILD.host_job(name): {"archives": leg(root, name)} for name in runners}
            self.assertEqual(invoke(root, "stored-hosts", "archives", STORED=needs(reported)).returncode, 0)
            absent = needs({**reported, "macos_15": {"archives": "0" * 64}})
            self.assertEqual(invoke(root, "stored-hosts", "archives", STORED=absent).returncode, 1)
            (root / "archives/archives-macos-15").mkdir()
            self.assertEqual(invoke(root, "stored-hosts", "archives", STORED=needs(reported)).returncode, 1)
        with tempfile.TemporaryDirectory() as temp, mock.patch.object(BUILD, "ROOT", Path(temp)):
            root = Path(temp)
            with mock.patch.dict(os.environ, GITHUB_OUTPUT=str(root / "output")), self.assertRaises(ValueError):
                BUILD.report()
            for name in ("release", "glowcap-release", "scratch"):
                (root / "zig-out" / name).mkdir(parents=True)
                (root / "zig-out" / name / "product.tar.gz").write_bytes(name.encode())
            (root / "zig-out/release/SHA256SUMS").write_text("recorded\n")
            with mock.patch.dict(os.environ, GITHUB_OUTPUT=str(root / "output")):
                BUILD.report()
            stored = [root / "zig-out" / name for name in ("release/product.tar.gz", "release/SHA256SUMS")]
            stored.append(root / "zig-out/glowcap-release/product.tar.gz")
            self.assertEqual((root / "output").read_text(), f"archives={BUILD.digest_of(root / 'zig-out', stored)}\n")
            # A named directory reports every file it holds, as `stored` reads one back.
            (root / "output").write_text("")
            with mock.patch.dict(os.environ, GITHUB_OUTPUT=str(root / "output")):
                BUILD.report(root / "zig-out/scratch")
            scratch = BUILD.digest_of(root / "zig-out/scratch", [root / "zig-out/scratch/product.tar.gz"])
            self.assertEqual((root / "output").read_text(), f"archives={scratch}\n")
            kept = needs({"pypi-build": {"archives": scratch}})
            self.assertEqual(invoke(root, "stored", "zig-out/scratch", "pypi-build", STORED=kept).returncode, 0)
            (root / "zig-out/scratch/added.whl").write_bytes(b"added")
            self.assertEqual(invoke(root, "stored", "zig-out/scratch", "pypi-build", STORED=kept).returncode, 1)

    def test_the_image_context_is_the_checked_artifacts_own_product(self):
        for label, directory, accepted in (
            ("the host's product", "glowcap-release", True),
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

    def test_a_job_that_can_sign_runs_no_outside_action(self):
        signing = {name for name, job in RELEASE.items() if "id-token" in job.get("permissions", {})}
        self.assertEqual(signing, {"attest-archives", "release"})
        for name in signing:
            for found in RELEASE[name]["steps"]:
                with self.subTest(job=name, step=found.get("name") or found.get("uses")):
                    self.assertTrue(found.get("uses", "actions/").startswith(("actions/", "./")))

    def test_the_scanner_reads_the_reported_image_and_the_release_takes_its_reported_file(self):
        scan = RELEASE["image-sbom"]
        self.assertEqual(scan["permissions"], {"contents": "read"})
        self.assertEqual(scan["outputs"], {"sbom": "${{ steps.stored.outputs.sbom }}"})
        labels = [found.get("name") or found["uses"].split("@")[0] for found in scan["steps"]]
        self.assertEqual(
            labels,
            [
                "actions/checkout",
                "actions/download-artifact",
                "Load the image the Linux host reported",
                "Write the image's software bill of materials",
                "Report the bill of materials this job stores",
                "actions/upload-artifact",
            ],
        )
        load = step(scan, "Load the image the Linux host reported")
        self.assertEqual(load["run"], "python3 ci/release_image.py scan artifacts")
        self.assertEqual(load["env"], {"IMAGE_SHA256_AMD64": "${{ needs.ubuntu_24_04.outputs.image }}"})
        self.assertEqual(step(scan, "Report the bill of materials this job stores")["id"], "stored")
        self.assertEqual(
            run(scan, "Report the bill of materials this job stores"), "python3 ci/release_image.py report-sbom"
        )
        release = RELEASE["release"]
        names = [found.get("name", "") for found in release["steps"]]
        taken = step(release, "Take the bill of materials the scan job reported")
        self.assertEqual(taken["run"], "python3 ci/release_image.py sbom artifacts")
        self.assertEqual(taken["env"], {"SBOM_SHA256": "${{ needs.image-sbom.outputs.sbom }}"})
        self.assertEqual(
            names.index(taken["name"]) + 1, names.index("Publish the versioned multi-platform Rooms image")
        )

    def test_every_attestation_precedes_the_public_release_and_the_packages_follow_it(self):
        names = [found.get("name", "") for found in RELEASE["release"]["steps"]]
        public = names.index("Fill the draft release, then make it public")
        attestations = [index for index, name in enumerate(names) if name.startswith("Attest ")]
        self.assertEqual(len(attestations), 4, "the checksums, the image, its bill of materials, and the seal")
        self.assertLess(max(attestations), public)
        self.assertLess(public, names.index("Publish the language packages at the tag"))

    def test_packaging_contracts_run_before_product_compilation(self):
        archives = HOST["archives"]
        names = [found.get("name") for found in archives["steps"]]
        before = names.index("Check release packaging contracts")
        self.assertLess(before, names.index("Install the matching browser compiler"))
        self.assertLess(before, names.index("Build the release archives"))
        packaging = step(archives, "Check release packaging contracts")
        self.assertEqual(packaging["run"], "zig build glowcap-package-test --summary all")
        self.assertNotIn("continue-on-error", packaging)

    def test_sidecar_inspection_uses_the_producing_rust_toolchain(self):
        self.assertRegex(text(".devcontainer/image/rust.sh"), r"rustup component add [^\n]*\bllvm-tools\b")
        [rust] = [found for found in HOST["archives"]["steps"] if found.get("uses") == "./.github/actions/rust"]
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
        self.assertEqual(run(HOST["archives"], "Fetch pinned Zig dependencies"), "python3 ci/gates.py fetch")

    def test_archive_build_selects_the_sdk_only_for_a_macos_target(self):
        self.assertEqual(
            run(HOST["archives"], "Build the release archives"),
            'python3 ci/release_build.py archives "$RELEASE_TARGET"',
        )
        self.assertEqual(HOST["archives"]["env"]["RELEASE_TARGET"], "${{ inputs.target }}")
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
        archives = HOST["archives"]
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
