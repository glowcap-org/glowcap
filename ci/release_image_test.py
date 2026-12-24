"""ci/release_image.py builds, exercises, and publishes the versioned Rooms image.

The build and exercise verbs run against a recording docker and git
command, which hold each command to the arguments the release image needs. The
publisher runs against a fake docker that answers as a registry in each
state: nothing published, everything published, one platform published, a
platform or the index holding another image, and a platform missing. A stored
image that is not the one its build job reported is refused before any effect. Docker,
OCI, and mixed source formats exercise the index's metadata constraints.
Retries run in process with the registry's reads, pushes, and delay replaced.
It never reaches a registry.
"""

import contextlib
import hashlib
import io
import itertools
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from workflows import ROOT, jobs, run, stub

PUBLISHING = {
    "IMAGE": "ghcr.io/owner/rooms",
    "VERSION": "0.1.0",
    "GITHUB_ACTOR": "actor",
    "GH_TOKEN": "token",
    "IMAGE_SHA256_AMD64": "a" * 64,
    "IMAGE_SHA256_ARM64": "b" * 64,
}


class Stop(Exception):
    """Raised by a fake docker to end publication at the platform a test does not reach."""


def loads(limit):
    """A check that raises Stop at the image load after `limit` platforms."""
    seen = []

    def check(arguments):
        if arguments[:2] == ("image", "load"):
            seen.append(arguments)
            if len(seen) > limit:
                raise Stop

    return check


REPOSITORY = "owner/project"
TAG = "v0.1.0"


class ReleaseImage(unittest.TestCase):
    def test_image_publication_reuses_matching_tags_and_refuses_conflicts(self):
        release = jobs(".github/workflows/release.yml")["release"]
        script = run(release, "Publish the versioned multi-platform Rooms image")
        self.assertEqual(script, "python3 ci/release_image.py publish artifacts")
        docker = r"""#!/usr/bin/env python3
import hashlib, json, os, sys
from pathlib import Path
args = sys.argv[1:]
with open('calls', 'a') as output:
    output.write(json.dumps(args) + '\n')
mode = os.environ['IMAGE_MODE']
media_type = os.environ['IMAGE_MEDIA_TYPE']
def manifest(arch):
    kind = media_type
    if kind == 'mixed':
        kind = ('application/vnd.docker.distribution.manifest.v2+json' if arch == 'amd64'
                else 'application/vnd.oci.image.manifest.v1+json')
    return json.dumps({'mediaType': kind, 'config': {'digest': 'sha256:expected'}, 'arch': arch})
def index():
    return json.dumps({'manifests': [
        {'platform': {'os': 'linux', 'architecture': arch},
         'digest': 'sha256:' + hashlib.sha256((manifest(arch) + '\n').encode()).hexdigest()}
        for arch in (('arm64',) if mode == 'missing-platform' else ('amd64', 'arm64'))]})
if args[0] == 'login':
    sys.stdin.read()
elif args[:2] == ['image', 'inspect']:
    print('sha256:expected')
elif args[:2] == ['image', 'push']:
    Path(args[-1].split('-')[-1] + '.pushed').touch()
elif args[:3] == ['buildx', 'imagetools', 'create']:
    annotations = [arg for arg in args if arg.startswith('--annotation=')]
    if media_type.startswith('application/vnd.docker.') and annotations:
        sys.exit('annotations are not supported for Docker manifest lists')
    if not media_type.startswith('application/vnd.docker.') and not annotations:
        sys.exit('OCI index metadata is missing')
    Path('index.pushed').touch()
elif args[:3] == ['buildx', 'imagetools', 'inspect']:
    arch = args[-1].split('-')[-1]
    arch = arch if arch in ('amd64', 'arm64') else 'index'
    if (mode == 'new' or (mode == 'partial' and arch != 'amd64')) and not Path(arch + '.pushed').exists():
        sys.exit('manifest unknown')
    if mode == 'conflict' and arch == 'arm64':
        print(json.dumps({'config': {'digest': 'sha256:other'}}))
    elif arch == 'index':
        print(index().replace('sha256:', 'sha256:other') if mode == 'index-conflict' else index())
    else:
        print(manifest(arch))
"""
        media_types = (
            "application/vnd.docker.distribution.manifest.v2+json",
            "application/vnd.oci.image.manifest.v1+json",
            "mixed",
        )
        modes = ("new", "existing", "partial", "conflict", "index-conflict", "missing-platform", "replaced")
        for media_type, mode in itertools.product(media_types, modes):
            with self.subTest(mode=mode, media_type=media_type), tempfile.TemporaryDirectory() as temp:
                directory = Path(temp)
                stub(directory, "docker", docker)
                for arch in ("amd64", "arm64"):
                    image = directory / f"artifacts/rooms-image-{arch}"
                    image.mkdir(parents=True)
                    name = f"glowcap-rooms-{TAG}-{arch}.docker.tar"
                    (image / name).write_bytes(b"image")
                result = subprocess.run(
                    [sys.executable, str(ROOT / "ci/release_image.py"), "publish", "artifacts"],
                    cwd=directory,
                    env=dict(
                        os.environ,
                        PATH=str(directory) + os.pathsep + os.environ["PATH"],
                        GH_TOKEN="test",
                        IMAGE="ghcr.io/owner/rooms",
                        VERSION="0.1.0",
                        GITHUB_ACTOR="actor",
                        GITHUB_REPOSITORY=REPOSITORY,
                        GITHUB_SHA="a" * 40,
                        IMAGE_MODE="new" if mode == "replaced" else mode,
                        IMAGE_MEDIA_TYPE=media_type,
                        IMAGE_SHA256_AMD64=hashlib.sha256(b"image").hexdigest(),
                        IMAGE_SHA256_ARM64=hashlib.sha256(b"built" if mode == "replaced" else b"image").hexdigest(),
                        GITHUB_OUTPUT=str(directory / "output"),
                    ),
                    capture_output=True,
                    text=True,
                    timeout=20,
                )
                self.assertEqual(result.returncode == 0, mode in ("new", "existing", "partial"), result.stderr)
                if result.returncode == 0:
                    # The subjects are the index the registry serves and the scanned platform's image.
                    self.assertRegex(
                        (directory / "output").read_text(),
                        r"^digest=sha256:[0-9a-f]{64}\nscanned=sha256:[0-9a-f]{64}\n$",
                    )
                if mode == "replaced":
                    self.assertIn("is not the image its build job saved", result.stderr)
                    self.assertFalse((directory / "calls").exists())
                    continue
                calls = [json.loads(line) for line in (directory / "calls").read_text().splitlines()]
                effects = [
                    call
                    for call in calls
                    if call[:2] == ["image", "push"] or call[:3] == ["buildx", "imagetools", "create"]
                ]
                self.assertEqual(len(effects), {"new": 3, "partial": 2}.get(mode, 0), calls)


class BillOfMaterials(unittest.TestCase):
    def invoke(self, directory, *arguments, **environment):
        return subprocess.run(
            [sys.executable, str(ROOT / "ci/release_image.py"), *arguments],
            cwd=directory,
            env=dict(
                os.environ,
                PATH=str(directory) + os.pathsep + os.environ["PATH"],
                VERSION="0.1.0",
                GITHUB_OUTPUT=str(directory / "output"),
                **environment,
            ),
            capture_output=True,
            text=True,
            timeout=20,
        )

    def test_the_scanner_is_given_only_the_image_its_build_job_reported(self):
        for stored, accepted in ((b"image", True), (b"replaced", False)):
            with self.subTest(stored=stored), tempfile.TemporaryDirectory() as temp:
                directory = Path(temp)
                stub(directory, "docker", '#!/bin/sh\necho "$@" >> calls\n')
                image = directory / "artifacts/rooms-image-amd64"
                image.mkdir(parents=True)
                (image / f"glowcap-rooms-{TAG}-amd64.docker.tar").write_bytes(stored)
                result = self.invoke(
                    directory, "scan", "artifacts", IMAGE_SHA256_AMD64=hashlib.sha256(b"image").hexdigest()
                )
                self.assertEqual(result.returncode == 0, accepted, result.stderr)
                self.assertEqual((directory / "calls").exists(), accepted)
                if not accepted:
                    self.assertIn("is not the image its build job saved", result.stderr)

    def test_the_release_takes_only_the_file_the_scan_job_reported(self):
        name = f"glowcap-rooms-{TAG}.spdx.json"
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            self.assertEqual(self.invoke(directory, "report-sbom").returncode, 1, "the scanner wrote nothing")
            (directory / "image-sbom").mkdir()
            (directory / "image-sbom" / name).write_bytes(b"scanned")
            self.assertEqual(self.invoke(directory, "report-sbom").returncode, 0)
            reported = hashlib.sha256(b"scanned").hexdigest()
            self.assertEqual((directory / "output").read_text(), f"sbom={reported}\n")
            (directory / "release-assets").mkdir()
            stored = directory / "artifacts/rooms-image-sbom"
            self.assertEqual(self.invoke(directory, "sbom", "artifacts", SBOM_SHA256=reported).returncode, 1)
            stored.mkdir(parents=True)
            (stored / name).write_bytes(b"replaced")
            refused = self.invoke(directory, "sbom", "artifacts", SBOM_SHA256=reported)
            self.assertEqual(refused.returncode, 1)
            self.assertIn("is not the bill of materials its scan job stored", refused.stderr)
            self.assertFalse((directory / "release-assets" / name).exists())
            (stored / name).write_bytes(b"scanned")
            self.assertEqual(self.invoke(directory, "sbom", "artifacts", SBOM_SHA256=reported).returncode, 0)
            self.assertEqual((directory / "release-assets" / name).read_bytes(), b"scanned")


class RegistryRefusal(unittest.TestCase):
    def test_a_refused_sign_in_is_tried_again_before_publication(self):
        import registry as REGISTRY
        import release_image as RELEASE

        refusal = subprocess.CalledProcessError(1, ["docker", "login"])
        calls: list[tuple[str, ...]] = []

        def docker(*arguments, stdin=None):
            loaded(arguments)
            calls.append(arguments)
            self.assertEqual(stdin, b"token")
            self.assertNotIn("token", arguments)
            if len(calls) == 1:
                raise refusal
            return b""

        loaded = loads(0)

        with (
            mock.patch.object(RELEASE, "docker", side_effect=docker),
            mock.patch.object(RELEASE, "verified_archive", return_value=Path("image.tar")),
            mock.patch.object(REGISTRY.time, "sleep") as sleep,
        ):
            with self.assertRaises(Stop):
                RELEASE.publish(Path("artifacts"), PUBLISHING)
        self.assertEqual([call[0] for call in calls], ["login", "login"])
        self.assertEqual(sleep.call_count, 1)

    def test_a_refused_push_reads_the_registry_again_before_pushing(self):
        import registry as REGISTRY
        import release_image as RELEASE

        manifest = json.dumps({"mediaType": "m", "config": {"digest": "sha256:expected"}}).encode()
        pushes: list[str] = []

        def docker(*arguments, stdin=None):
            loaded(arguments)
            if arguments[:2] == ("image", "push"):
                pushes.append(arguments[-1])
                raise subprocess.CalledProcessError(1, ["docker", *arguments])
            return b"sha256:expected\n" if arguments[:2] == ("image", "inspect") else b""

        loaded = loads(1)

        with (
            mock.patch.object(RELEASE, "docker", side_effect=docker),
            mock.patch.object(RELEASE, "verified_archive", return_value=Path("image.tar")),
            mock.patch.object(RELEASE, "remote", side_effect=[None, manifest]) as remote,
            mock.patch.object(REGISTRY.time, "sleep") as sleep,
        ):
            with self.assertRaises(Stop):
                RELEASE.publish(Path("artifacts"), PUBLISHING)
        # The refused push landed: the second attempt finds the image and pushes nothing.
        self.assertEqual(pushes, ["ghcr.io/owner/rooms:v0.1.0-amd64"])
        self.assertEqual(remote.call_count, 2)
        self.assertEqual(sleep.call_count, 1)

    def platform_push(self, served):
        """Publish the first platform against a registry that serves `served` in turn."""
        import registry as REGISTRY
        import release_image as RELEASE

        pushes: list[str] = []

        def docker(*arguments, stdin=None):
            loaded(arguments)
            if arguments[:2] == ("image", "push"):
                pushes.append(arguments[-1])
            return b"sha256:expected\n" if arguments[:2] == ("image", "inspect") else b""

        loaded = loads(1)
        with (
            mock.patch.object(RELEASE, "docker", side_effect=docker),
            mock.patch.object(RELEASE, "verified_archive", return_value=Path("image.tar")),
            mock.patch.object(RELEASE, "remote", side_effect=served),
            mock.patch.object(REGISTRY.time, "sleep") as sleep,
            contextlib.redirect_stderr(io.StringIO()) as stderr,
        ):
            try:
                RELEASE.publish(Path("artifacts"), PUBLISHING)
            except Stop:
                pass
        return pushes, sleep.call_count, stderr.getvalue()

    @staticmethod
    def manifest(digest):
        return json.dumps({"mediaType": "m", "config": {"digest": digest}}).encode()

    def test_a_pushed_tag_the_registry_does_not_serve_yet_is_read_again(self):
        pushes, sleeps, _ = self.platform_push([None, None, self.manifest("sha256:expected")])
        self.assertEqual(pushes, ["ghcr.io/owner/rooms:v0.1.0-amd64"])
        self.assertEqual(sleeps, 1)

    def test_a_push_that_serves_another_image_is_refused(self):
        with self.assertRaises(SystemExit):
            self.platform_push([None, self.manifest("sha256:other")])

    def test_a_registry_read_is_absent_or_a_refusal_a_retry_may_clear(self):
        import registry as REGISTRY
        import release_image as RELEASE

        def answer(stderr):
            return mock.patch.object(
                RELEASE.subprocess, "run", return_value=subprocess.CompletedProcess([], 1, b"", stderr)
            )

        with answer(b"ERROR: manifest unknown\n"):
            self.assertIsNone(RELEASE.remote("ghcr.io/owner/rooms:v0.1.0"))
        with answer(b"ERROR: context deadline exceeded\n"), self.assertRaises(REGISTRY.Refused):
            RELEASE.remote("ghcr.io/owner/rooms:v0.1.0")
        refusal = REGISTRY.Refused("ghcr.io/owner/rooms:v0.1.0-amd64: context deadline exceeded")
        with self.assertRaises(REGISTRY.Refused):
            self.platform_push([refusal] * REGISTRY.ATTEMPTS)

    def test_a_refused_index_push_reads_the_registry_again_before_pushing(self):
        import registry as REGISTRY
        import release_image as RELEASE

        reference = "ghcr.io/owner/rooms:v0.1.0"
        manifests = {
            arch: json.dumps({"mediaType": "m", "config": {"digest": "sha256:expected"}, "arch": arch}).encode()
            for arch in RELEASE.PLATFORMS
        }
        index = json.dumps(
            {
                "manifests": [
                    {
                        "platform": {"os": "linux", "architecture": arch},
                        "digest": "sha256:" + hashlib.sha256(manifest).hexdigest(),
                    }
                    for arch, manifest in manifests.items()
                ]
            }
        ).encode()
        indexes = iter([None, None, index])
        creates = []

        def remote(name):
            return next(indexes) if name == reference else manifests[name.rsplit("-", 1)[1]]

        def docker(*arguments, stdin=None):
            if arguments[:3] == ("buildx", "imagetools", "create"):
                creates.append(arguments)
                if len(creates) == 1:
                    raise subprocess.CalledProcessError(1, ["docker", *arguments], stderr=b"connection reset\n")
            return b"sha256:expected\n" if arguments[:2] == ("image", "inspect") else b""

        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary) / "output"
            env = {
                "IMAGE": "ghcr.io/owner/rooms",
                "VERSION": "0.1.0",
                "GITHUB_ACTOR": "actor",
                "GH_TOKEN": "token",
                "GITHUB_REPOSITORY": REPOSITORY,
                "GITHUB_SHA": "a" * 40,
                "GITHUB_OUTPUT": str(output),
                "IMAGE_SHA256_AMD64": "a" * 64,
                "IMAGE_SHA256_ARM64": "b" * 64,
            }
            with (
                mock.patch.object(RELEASE, "docker", side_effect=docker),
                mock.patch.object(RELEASE, "verified_archive", return_value=Path("image.tar")),
                mock.patch.object(RELEASE, "remote", side_effect=remote),
                mock.patch.object(REGISTRY.time, "sleep") as sleep,
                contextlib.redirect_stdout(io.StringIO()) as printed,
            ):
                RELEASE.publish(Path("artifacts"), env)
            scanned = hashlib.sha256(manifests[RELEASE.SCANNED]).hexdigest()
            self.assertEqual(
                output.read_text(), f"digest=sha256:{hashlib.sha256(index).hexdigest()}\nscanned=sha256:{scanned}\n"
            )
        self.assertEqual(len(creates), 2)
        self.assertEqual(sleep.call_count, 1)
        self.assertIn("Index push attempt 1/3 failed: connection reset.", printed.getvalue())

    def test_a_refusal_left_after_every_attempt_ends_with_a_release_image_message(self):
        import registry as REGISTRY
        import release_image as RELEASE

        names = RELEASE.ENVIRONMENT["publish"]
        with (
            mock.patch.dict(os.environ, {name: "set" for name in names}),
            mock.patch.object(RELEASE, "publish", side_effect=REGISTRY.Refused("tag: context deadline exceeded")),
            contextlib.redirect_stderr(io.StringIO()) as stderr,
            self.assertRaises(SystemExit) as exit,
        ):
            RELEASE.main(["publish", "artifacts"])
        self.assertEqual(exit.exception.code, 1)
        self.assertEqual(stderr.getvalue(), "release-image: tag: context deadline exceeded\n")

    def test_an_image_off_the_signed_in_registry_is_refused_before_sign_in(self):
        import release_image as RELEASE

        env = {"IMAGE": "example.org/owner/rooms", "VERSION": "0.1.0", "GITHUB_ACTOR": "actor", "GH_TOKEN": "token"}
        with (
            mock.patch.object(RELEASE, "docker") as docker,
            contextlib.redirect_stderr(io.StringIO()) as stderr,
            self.assertRaises(SystemExit),
        ):
            RELEASE.publish(Path("artifacts"), env)
        docker.assert_not_called()
        self.assertIn("is not on ghcr.io", stderr.getvalue())


class ImageBuild(unittest.TestCase):
    RECORDER = """#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
name = Path(sys.argv[0]).name
with open(os.environ['CALLS'], 'a') as log:
    log.write(json.dumps([name, *sys.argv[1:], os.environ.get('SOURCE_DATE_EPOCH')]) + '\\n')
if name == 'git':
    print('1700000000')
elif sys.argv[1:3] == ['image', 'save']:
    Path(sys.argv[4]).write_bytes(b'image')
sys.exit(int(os.environ.get('FAIL_' + name.upper(), '0')))
"""

    def verb(self, verb, **env):
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            for name in ("docker", "git"):
                stub(directory, name, self.RECORDER)
            (directory / "tools/check").mkdir(parents=True)
            (directory / "tools/check/glowcap_release_image.py").write_text(self.RECORDER)
            result = subprocess.run(
                [sys.executable, str(ROOT / "ci/release_image.py"), verb],
                cwd=directory,
                env={
                    **{key: value for key, value in os.environ.items() if key != "SOURCE_DATE_EPOCH"},
                    "PATH": str(directory) + os.pathsep + os.environ["PATH"],
                    "CALLS": str(directory / "calls"),
                    "IMAGE": "ghcr.io/owner/rooms",
                    "VERSION": "0.1.0",
                    "IMAGE_ARCH": "arm64",
                    "GITHUB_REPOSITORY": REPOSITORY,
                    "GITHUB_SHA": "a" * 40,
                    "GITHUB_OUTPUT": str(directory / "output"),
                    **env,
                },
                capture_output=True,
                text=True,
                timeout=20,
            )
            calls = (directory / "calls").read_text().splitlines() if (directory / "calls").exists() else []
            output = directory / "output"
            return result, [json.loads(line) for line in calls], output.read_text() if output.exists() else None

    def test_the_build_steps_call_the_verbs(self):
        images = jobs(".github/workflows/release-host.yml")["image"]
        for name, verb in (
            ("Build the exact Docker image artifact", "build"),
            ("Load and exercise the exact image artifact", "exercise"),
        ):
            self.assertEqual(run(images, name), f"python3 ci/release_image.py {verb}")

    def test_build_makes_the_exact_image_at_the_commit_time_and_reports_its_digest(self):
        result, calls, output = self.verb("build")
        self.assertEqual(result.returncode, 0, result.stderr)
        tag = f"ghcr.io/owner/rooms:{TAG}-arm64"
        self.assertEqual(
            calls,
            [
                ["git", "show", "-s", "--format=%ct", "a" * 40, None],
                [
                    "docker",
                    "buildx",
                    "build",
                    "--platform",
                    "linux/arm64",
                    "--build-arg",
                    "SOURCE_DATE_EPOCH",
                    "--file",
                    "image-context/share/glowcap/deployment/rooms.Dockerfile",
                    "--label",
                    f"org.opencontainers.image.source=https://github.com/{REPOSITORY}",
                    "--label",
                    "org.opencontainers.image.revision=" + "a" * 40,
                    "--label",
                    f"org.opencontainers.image.version={TAG}",
                    "--tag",
                    tag,
                    "--load",
                    "image-context",
                    "1700000000",
                ],
                [
                    "docker",
                    "image",
                    "save",
                    "--output",
                    f"image-artifact/glowcap-rooms-{TAG}-arm64.docker.tar",
                    tag,
                    None,
                ],
            ],
        )
        self.assertEqual(output, f"image={hashlib.sha256(b'image').hexdigest()}\n")
        image = jobs(".github/workflows/release-host.yml")["image"]
        [build] = [found for found in image["steps"] if found.get("id") == "build"]
        self.assertEqual(build["run"], "python3 ci/release_image.py build")
        self.assertEqual(image["outputs"], {"image": "${{ steps.build.outputs.image }}"})

    def test_exercise_loads_the_saved_image_and_checks_it(self):
        result, calls, _ = self.verb("exercise")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            calls,
            [
                ["docker", "image", "load", "--input", f"image-artifact/glowcap-rooms-{TAG}-arm64.docker.tar", None],
                ["glowcap_release_image.py", f"ghcr.io/owner/rooms:{TAG}-arm64", "arm64", None],
            ],
        )

    def test_a_failed_command_or_missing_environment_is_refused(self):
        result, calls, output = self.verb("build", FAIL_DOCKER="3")
        self.assertEqual(result.returncode, 1)
        self.assertTrue(result.stderr.startswith("release-image: docker buildx build"), result.stderr)
        self.assertIsNone(output)
        result, calls, _ = self.verb("build", IMAGE="")
        self.assertEqual(result.returncode, 1)
        self.assertIn("missing environment: IMAGE", result.stderr)
        self.assertEqual(calls, [])


if __name__ == "__main__":
    unittest.main()
