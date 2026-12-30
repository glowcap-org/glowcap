"""CI image preparation contracts, for infrastructure-check."""

import contextlib
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import image as IMAGE
import registry as REGISTRY
from workflows import ROOT, jobs, workflow

DIGEST = "sha256:" + "a" * 64
REF = "ghcr.io/glowcap-org/glowcap/devcontainer@" + DIGEST


class ImageTest(unittest.TestCase):
    def test_warm_image_never_builds_or_publishes(self):
        with (
            mock.patch.object(IMAGE, "resolve", return_value=REF),
            mock.patch.object(IMAGE, "fingerprint", return_value="b" * 64),
            mock.patch.object(IMAGE, "reference", return_value=REF.split("@")[0]),
            mock.patch.object(IMAGE, "run") as run,
            mock.patch.object(IMAGE, "output") as output,
        ):
            IMAGE.prepare(False)
            run.assert_not_called()
            output.assert_called_once_with(image=REF, archive="false")

    def test_cold_paths_build_once_and_only_trusted_run_publishes(self):
        for publish in (False, True):
            with (
                self.subTest(publish=publish),
                mock.patch.dict(
                    os.environ, {"GITHUB_EVENT_NAME": "push", "GITHUB_REF": "refs/heads/dev", "RUNNER_TEMP": "/tmp"}
                ),
                mock.patch.object(IMAGE, "resolve", side_effect=[None, REF]),
                mock.patch.object(IMAGE, "fingerprint", return_value="b" * 64),
                mock.patch.object(IMAGE, "reference", return_value=REF.split("@")[0]),
                mock.patch.object(IMAGE, "run", return_value=DIGEST) as run,
                mock.patch.object(IMAGE, "output") as output,
            ):
                IMAGE.prepare(publish)
                calls = [call.args for call in run.call_args_list]
                self.assertEqual(sum(call[:2] == ("devcontainer", "build") for call in calls), 1)
                self.assertEqual(any(call[:2] == ("docker", "push") for call in calls), publish)
                self.assertEqual(any(call[:2] == ("docker", "save") for call in calls), not publish)
                output.assert_called_once_with(image=REF if publish else DIGEST, archive="false" if publish else "true")
        with (
            mock.patch.dict(os.environ, {"GITHUB_EVENT_NAME": "pull_request", "GITHUB_REF": "refs/heads/dev"}),
            mock.patch.object(IMAGE, "run") as run,
        ):
            with self.assertRaises(ValueError):
                IMAGE.prepare(True)
            run.assert_not_called()

    def test_failed_alias_update_cannot_leave_a_completed_cache_entry(self):
        published = set()
        refused = []
        repository = REF.split("@")[0]
        tag = repository + ":inputs-" + "b" * 64

        def publish(*args, **kwargs):
            if args[:2] == ("docker", "push"):
                if args[2] == repository + ":ci":
                    refused.append(args[2])
                    raise subprocess.CalledProcessError(1, args)
                published.add(args[2])
            return ""

        with (
            mock.patch.dict(os.environ, {"GITHUB_EVENT_NAME": "push", "GITHUB_REF": "refs/heads/dev"}),
            mock.patch.object(IMAGE, "reference", return_value=repository),
            mock.patch.object(IMAGE, "fingerprint", return_value="b" * 64),
            mock.patch.object(IMAGE, "resolve", side_effect=lambda value, **kw: REF if value in published else None),
            mock.patch.object(IMAGE, "run", side_effect=publish),
            mock.patch.object(IMAGE, "output") as output,
            mock.patch.object(REGISTRY.time, "sleep"),
        ):
            for attempt in range(2):
                with self.subTest(attempt=attempt):
                    with self.assertRaises(subprocess.CalledProcessError):
                        IMAGE.prepare(True)
                    self.assertNotIn(tag, published)
            output.assert_not_called()
        # Each run tries the refused alias push again before it gives up.
        self.assertEqual(len(refused), 2 * REGISTRY.ATTEMPTS)

    def test_lookup_distinguishes_miss_permissions_and_outage(self):
        for message, readonly, allowed in [
            ("manifest unknown", False, True),
            ("ghcr.io/glowcap-org/glowcap/devcontainer:test: not found", False, True),
            ("unexpected status from HEAD request: 404 Not Found", False, True),
            ("lookup ghcr.io: host not found", True, False),
            ("exec: docker-credential-secretservice: executable file not found in $PATH", True, False),
            ("403 denied", True, True),
            ("403 denied", False, False),
            ("connection timed out", True, False),
        ]:
            result = subprocess.CompletedProcess([], 1, "", message)
            with (
                self.subTest(message=message, readonly=readonly),
                mock.patch.object(IMAGE.subprocess, "run", return_value=result),
            ):
                if allowed:
                    self.assertIsNone(IMAGE.resolve(REF.split("@")[0] + ":test", readonly=readonly))
                else:
                    with self.assertRaises(RuntimeError):
                        IMAGE.resolve(REF.split("@")[0] + ":test", readonly=readonly)
        with mock.patch.object(IMAGE.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, DIGEST, "")):
            self.assertEqual(IMAGE.resolve(REF.split("@")[0] + ":test", readonly=True), REF)
        with mock.patch.object(IMAGE.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "mutable", "")):
            with self.assertRaises(ValueError):
                IMAGE.resolve(REF, readonly=True)

    def test_consumer_has_no_build_and_preserves_declared_environment(self):
        # Read the actual declarations used by the startup verifier, then run
        # that verifier with the generated consumer's environment.
        source = (ROOT / ".devcontainer/docker-compose.yml").read_text()
        block = source.split("    environment:\n", 1)[1].split("    volumes:", 1)[0]
        environment = {}
        for line in block.splitlines():
            if line.startswith("      ") and not line.strip().startswith("#") and ":" in line:
                key, value = line.strip().split(":", 1)
                if "${" not in value:
                    environment[key] = value.strip()
        compose = {"services": {"glowcap-dev": {"build": {"context": ".."}, "environment": environment.copy()}}}
        config, compose = IMAGE.consumer_config(
            {
                "service": "glowcap-dev",
                "features": {"test": {}},
                "postCreateCommand": "bash .devcontainer/hooks/post-create.sh",
            },
            compose,
            REF,
            Path("/tmp/compose.json"),
        )
        service = compose["services"]["glowcap-dev"]
        self.assertNotIn("build", service)
        self.assertNotIn("features", config)
        self.assertNotIn("postCreateCommand", config)
        self.assertEqual(service["image"], REF)
        self.assertEqual(service["environment"], environment)
        work = environment["ZIG_LOCAL_CACHE_DIR"].rsplit("/", 1)[0]
        self.assertEqual(
            {volume["target"]: Path(volume["source"]).name for volume in service["volumes"]},
            {
                environment["ZIG_LOCAL_PKG_DIR"]: "zig-pkg",
                environment["ZIG_LOCAL_CACHE_DIR"]: "zig-local",
                work + "/cargo": "cargo-build",
            },
        )
        self.assertTrue(environment["CARGO_BUILD_BUILD_DIR"].startswith(work + "/cargo/"))
        env = dict(os.environ, **environment, GLOWCAP_DEVCONTAINER_DIR="/test")
        command = ["bash", str(ROOT / ".devcontainer/hooks/verify-compose-env.sh")]
        result = subprocess.run(command, env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        env["ZIG_LOCAL_PKG_DIR"] = "/home/vscode/.cache/glowcap/ci/zig-pkg"
        result = subprocess.run(command, env=env, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("ZIG_LOCAL_PKG_DIR", result.stderr)

    def test_pull_tries_again_after_a_refusal_and_reports_the_last_one(self):
        refusals = [subprocess.CalledProcessError(code, ("docker", "pull", REF)) for code in (1, 2, 3)]
        timed_out = subprocess.TimeoutExpired(("docker", "pull", REF), 900)
        for outcomes, attempts, raised in [
            ([refusals[0], ""], 2, None),
            (refusals, 3, refusals[2]),
            ([timed_out], 1, timed_out),
        ]:
            with (
                self.subTest(attempts=attempts, raised=raised),
                mock.patch.object(IMAGE, "run", side_effect=outcomes) as run,
                mock.patch.object(REGISTRY.time, "sleep") as sleep,
            ):
                if raised is None:
                    IMAGE.pull(REF)
                else:
                    with self.assertRaises(type(raised)) as caught:
                        IMAGE.pull(REF)
                    self.assertIs(caught.exception, raised)
                self.assertEqual(run.call_count, attempts)
                self.assertEqual(sleep.call_count, attempts - 1)
                run.assert_called_with("docker", "pull", REF, timeout=IMAGE.TRANSFER)

    def test_login_tries_again_after_a_refusal_and_passes_the_token_on_stdin(self):
        login = ("docker", "login", "ghcr.io", "--username", "actor", "--password-stdin")
        refusal = subprocess.CalledProcessError(1, login)
        with (
            mock.patch.dict(os.environ, {"GH_TOKEN": "token", "GITHUB_ACTOR": "actor"}),
            mock.patch.object(IMAGE, "run", side_effect=[refusal, ""]) as run,
            mock.patch.object(REGISTRY.time, "sleep") as sleep,
        ):
            IMAGE.login()
        self.assertEqual(run.call_count, 2)
        self.assertEqual(sleep.call_count, 1)
        run.assert_called_with(*login, timeout=IMAGE.QUICK, stdin="token")
        self.assertTrue(all(argument != "token" for call in run.call_args_list for argument in call.args))

    def test_a_refused_push_is_tried_again(self):
        refusal = subprocess.CalledProcessError(1, ("docker", "push", REF))
        with (
            mock.patch.object(IMAGE, "run", side_effect=[refusal, ""]) as run,
            mock.patch.object(REGISTRY.time, "sleep") as sleep,
        ):
            IMAGE.push(REF)
        self.assertEqual(run.call_count, 2)
        self.assertEqual(sleep.call_count, 1)
        run.assert_called_with("docker", "push", REF, timeout=IMAGE.TRANSFER)

    def test_a_retry_names_the_refusal_and_never_the_command(self):
        refusal = subprocess.CalledProcessError(
            1, ("docker", "login", "secret"), stderr=b"Error\nGet https://ghcr.io/v2/: context deadline exceeded\n"
        )
        with mock.patch.object(REGISTRY.time, "sleep"), contextlib.redirect_stdout(io.StringIO()) as printed:
            REGISTRY.retried("Registry sign-in", mock.Mock(side_effect=[refusal, None]))
        self.assertIn(
            "Registry sign-in attempt 1/3 failed: Get https://ghcr.io/v2/: context deadline exceeded.",
            printed.getvalue(),
        )
        self.assertNotIn("secret", printed.getvalue())

    def test_a_push_refused_every_time_reports_the_last_refusal(self):
        refusal = subprocess.CalledProcessError(1, ("docker", "push", REF))
        with (
            mock.patch.object(IMAGE, "run", side_effect=[refusal] * REGISTRY.ATTEMPTS) as run,
            mock.patch.object(REGISTRY.time, "sleep") as sleep,
            self.assertRaises(subprocess.CalledProcessError),
        ):
            IMAGE.push(REF)
        self.assertEqual(run.call_count, REGISTRY.ATTEMPTS)
        self.assertEqual(sleep.call_count, REGISTRY.ATTEMPTS - 1)

    def test_a_command_that_spends_its_time_bound_is_not_tried_again(self):
        expired = subprocess.TimeoutExpired(("docker", "pull", REF), IMAGE.TRANSFER)
        with (
            mock.patch.object(IMAGE, "run", side_effect=expired) as run,
            mock.patch.object(REGISTRY.time, "sleep") as sleep,
            self.assertRaises(subprocess.TimeoutExpired),
        ):
            IMAGE.pull(REF)
        self.assertEqual(run.call_count, 1)
        sleep.assert_not_called()

    def test_the_devcontainer_action_signs_in_through_the_retry(self):
        steps = workflow(".github/actions/devcontainer-cli/action.yml")["runs"]["steps"]
        self.assertIn("python3 ci/image.py login", [step.get("run") for step in steps])
        with mock.patch.object(IMAGE, "login") as login, mock.patch.object(sys, "argv", ["image.py", "login"]):
            IMAGE.main()
        login.assert_called_once_with()

    def test_login_refuses_without_a_token_or_actor(self):
        for env in ({"GITHUB_ACTOR": "actor"}, {"GH_TOKEN": "token"}):
            with (
                self.subTest(env=sorted(env)),
                mock.patch.dict(os.environ, env, clear=True),
                mock.patch.object(IMAGE, "run") as run,
            ):
                with self.assertRaises(ValueError):
                    IMAGE.login()
                run.assert_not_called()

    def test_same_job_and_archive_starts_use_verified_id_for_uid_adjustment(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / ".devcontainer").mkdir()
            archive = root / "devcontainer.tar"
            config = {"configuration": {"service": "glowcap-dev"}}
            compose = {
                "services": {
                    "glowcap-dev": {
                        "build": {"context": ".."},
                        "environment": {
                            "ZIG_LOCAL_PKG_DIR": "/declared/work/zig-pkg",
                            "ZIG_LOCAL_CACHE_DIR": "/declared/work/zig-local",
                        },
                    }
                }
            }

            def response(*args, **kwargs):
                if args[:2] == ("devcontainer", "read-configuration"):
                    return json.dumps(config)
                if args[:2] == ("docker", "compose"):
                    return json.dumps(compose)
                return ""

            for same_job in (True, False):
                archive.write_bytes(b"fixture")
                with (
                    self.subTest(same_job=same_job),
                    mock.patch.object(IMAGE, "ROOT", root),
                    mock.patch.dict(os.environ, {"RUNNER_TEMP": str(root)}),
                    mock.patch.multiple(
                        IMAGE.state,
                        ZIG_PACKAGES=root / "zig-pkg",
                        ZIG_LOCAL=root / "zig-local",
                        CARGO_BUILD=root / "cargo-build",
                    ),
                    mock.patch.object(IMAGE, "run", side_effect=response) as run,
                    mock.patch.object(IMAGE, "resolve_or_build", return_value=DIGEST),
                    mock.patch.object(IMAGE, "output") as output,
                ):
                    if same_job:
                        IMAGE.prepare(False, start_here=True)
                        output.assert_called_once_with(image=DIGEST, archive="false")
                    else:
                        IMAGE.start(DIGEST)
                    calls = [call.args for call in run.call_args_list]
                    local_name = "glowcap-ci:" + "a" * 64
                    self.assertEqual(archive.exists(), same_job)
                    self.assertFalse(any(call[:2] == ("docker", "save") for call in calls))
                    self.assertEqual(any(call[:2] == ("docker", "load") for call in calls), not same_job)
                    self.assertLess(
                        calls.index(("docker", "image", "inspect", DIGEST)),
                        calls.index(("docker", "tag", DIGEST, local_name)),
                    )
                    rendered = json.loads((root / ".devcontainer/.ci/compose.json").read_text())
                    self.assertEqual(rendered["services"]["glowcap-dev"]["image"], local_name)
                    self.assertFalse(any(call[:2] == ("devcontainer", "build") for call in calls))
                    with self.assertRaises(ValueError):
                        IMAGE.start("ghcr.io/glowcap-org/glowcap/devcontainer:ci")

    def test_runner_disk_is_reclaimed_before_the_image_starts(self):
        # Every job that starts the devcontainer frees the hosted runner's disk
        # first, and what goes is listed once, in this module.
        for path in (".github/workflows/check-group.yml", ".github/actions/image/action.yml"):
            with self.subTest(path=path):
                document = workflow(path)
                owners = document["jobs"].values() if "jobs" in document else [document["runs"]]
                scripts = [step.get("run") for owner in owners for step in owner["steps"]]
                self.assertIn("python3 ci/image.py reclaim", scripts)
        for path in (".github/workflows/pages.yml", ".github/workflows/agent-tools.yml"):
            with self.subTest(path=path):
                steps = [step for job in jobs(path).values() for step in job["steps"]]
                consumers = [step for step in steps if step.get("uses") == "./.github/actions/image"]
                self.assertEqual([step["with"]["start"] for step in consumers], [True])
        self.assertIn("/usr/share/dotnet", IMAGE.RUNNER_SDKS)

    def test_runner_disk_is_reclaimed_only_below_what_a_job_needs(self):
        for free, removed in ((86, False), (60, False), (59, True)):
            with (
                self.subTest(free=free),
                mock.patch.object(IMAGE.shutil, "disk_usage", return_value=mock.Mock(free=free * 1_000_000_000)),
                mock.patch.object(IMAGE, "run") as run,
                mock.patch("builtins.print"),
                mock.patch.object(sys, "argv", ["image.py", "reclaim"]),
            ):
                IMAGE.main()
                self.assertEqual(bool(run.call_args_list), removed)
                if removed:
                    self.assertEqual(run.call_args_list[0].args[:3], ("sudo", "rm", "-rf"))
                    self.assertIn("/usr/share/dotnet", run.call_args_list[0].args)
                    self.assertEqual(run.call_args_list[1].args, ("docker", "image", "prune", "--all", "--force"))

    def test_fingerprint_covers_contents_names_and_modes(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "input").write_text("one")
            with (
                mock.patch.object(IMAGE, "ROOT", root),
                mock.patch.object(IMAGE, "run", return_value="100644 hash 0\tinput\0") as run,
            ):
                first = IMAGE.fingerprint()
                self.assertEqual(first, IMAGE.fingerprint())
                (root / "input").write_text("two")
                self.assertNotEqual(first, IMAGE.fingerprint())
                (root / "input").write_text("one")
                run.return_value = "100755 hash 0\tinput\0"
                self.assertNotEqual(first, IMAGE.fingerprint())
