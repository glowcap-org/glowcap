"""site/assets/install.sh: the one-command installer against a local release mirror.

Serves a fake releases listing and a release directory over HTTP from this
process, with a product archive whose bin/glowcap records its arguments, and
runs the installer with its two mirror overrides pointed at that server. The
ordinary path installs the newest release or a pinned version. Every refusal
exits 1 before the product runs, and the checksum file is read before any
archive is requested, so a missing release and a missing platform read
differently. Needs sh, curl, tar, and a checksum tool, as
the installer does.
"""

import faulthandler
import functools
import hashlib
import io
import json
import os
import platform
import re
import signal
import subprocess
import tarfile
import tempfile
import threading
import unittest
from http.server import SimpleHTTPRequestHandler
from pathlib import Path

from loopback_http import LoopbackHTTPServer

ROOT = Path(__file__).resolve().parents[2]
INSTALLER = ROOT / "site/assets/install.sh"
VERSION = "0.10.12"
TARGET = (
    {"x86_64": "x86_64", "amd64": "x86_64", "aarch64": "aarch64", "arm64": "aarch64"}[platform.machine()]
    + "-"
    + {"Linux": "linux", "Darwin": "macos"}[platform.system()]
)
ARCHIVE = f"glowcap-v{VERSION}-{TARGET}.tar.gz"
NEXT_PAGES = {"/releases.json": "/releases.json?page=2", "/interrupted.json": "/interrupted.json?page=2"}


def product_archive():
    """A product whose bin/glowcap writes its arguments to $GLOWCAP_TEST_RECORD."""
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w:gz") as archive:
        script = b'#!/bin/sh\nprintf \'%s\\n\' "$@" > "$GLOWCAP_TEST_RECORD"\n'
        member = tarfile.TarInfo("bin/glowcap")
        member.size, member.mode = len(script), 0o755
        archive.addfile(member, io.BytesIO(script))
    return buffer.getvalue()


class QuietHandler(SimpleHTTPRequestHandler):
    requests: list[str] = []

    def log_message(self, *_):
        pass

    def do_GET(self):
        type(self).requests.append(self.path)
        if self.path == "/releases.json?page=2":
            self.path = "/next.json"
        elif self.path == "/interrupted.json?page=2":
            self.send_error(503)
            return
        try:
            super().do_GET()
        except (BrokenPipeError, ConnectionResetError):
            # curl can reject the oversized checksum file from Content-Length alone.
            if self.path != "/v0.9.5/SHA256SUMS":
                raise

    def end_headers(self):
        if next_page := NEXT_PAGES.get(self.path):
            self.send_header("Link", f'<{next_page}>; rel="next"')
        super().end_headers()


class Installer(unittest.TestCase):
    temporary: tempfile.TemporaryDirectory[str]
    server: LoopbackHTTPServer
    base: str

    @classmethod
    def setUpClass(cls):
        cls.temporary = tempfile.TemporaryDirectory()
        mirror = Path(cls.temporary.name) / "mirror"
        release = mirror / f"v{VERSION}"
        release.mkdir(parents=True)
        archive = product_archive()
        (release / ARCHIVE).write_bytes(archive)
        digest = hashlib.sha256(archive).hexdigest()
        (release / "SHA256SUMS").write_text(f"{digest}  {ARCHIVE}\n{'0' * 64}  glowcap-c-v{VERSION}-{TARGET}.tar.gz\n")
        earlier = {"tag_name": "v0.9.99", "draft": False}
        (mirror / "releases.json").write_text(json.dumps([earlier, {"tag_name": "v0.10.2", "draft": False}]))
        (mirror / "next.json").write_text(
            json.dumps(
                [
                    {"draft": True, "tag_name": "v0.11.0"},
                    {"tag_name": "v0.020.0", "draft": False},
                    {"tag_name": "v1.0.0", "draft": False},
                    {"tag_name": "site-media", "draft": False},
                    {
                        "tag_name": f"v{VERSION}",
                        "assets": [{"tag_name": "v0.97.0", "draft": True}],
                        "body": 'See {"tag_name":"v0.98.0","draft":false}',
                        "draft": False,
                        "prerelease": True,
                    },
                    earlier,
                ],
                indent=2,
            )
        )
        (mirror / "interrupted.json").write_text(json.dumps([earlier]))
        (mirror / "empty.json").write_text("[]")
        (mirror / "truncated.json").write_text('[{"tag_name":"v0.10.12","draft":false}')

        broken = mirror / "v0.9.1"
        broken.mkdir()
        (broken / f"glowcap-v0.9.1-{TARGET}.tar.gz").write_bytes(archive)
        (broken / "SHA256SUMS").write_text(f"{'f' * 64}  glowcap-v0.9.1-{TARGET}.tar.gz\n")
        lacking = mirror / "v0.9.2"
        lacking.mkdir()
        other = "aarch64-linux" if TARGET != "aarch64-linux" else "x86_64-linux"
        (lacking / "SHA256SUMS").write_text(
            f"{'a' * 64}  glowcap-v0.9.2-{other}.tar.gz\n{'b' * 64}  glowcap-v0.9.2-{TARGET}.tarXgz\n"
        )
        for version, hashes in (("0.9.3", ["short"]), ("0.9.4", [digest, digest])):
            ambiguous = mirror / f"v{version}"
            ambiguous.mkdir()
            (ambiguous / "SHA256SUMS").write_text(
                "".join(f"{value}  glowcap-v{version}-{TARGET}.tar.gz\n" for value in hashes)
            )
        over_limit = mirror / "v0.9.5"
        over_limit.mkdir()
        contract = json.loads((ROOT / "bindings/c-abi-resolve.json").read_text())
        entry = f"{digest}  glowcap-v0.9.5-{TARGET}.tar.gz\n"
        (over_limit / "SHA256SUMS").write_text(entry.ljust(contract["max_sums_bytes"] + 1, "\n"))
        handler = functools.partial(QuietHandler, directory=str(mirror))
        cls.server = LoopbackHTTPServer(handler)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()
        cls.base = f"http://127.0.0.1:{cls.server.server_address[1]}"

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()
        cls.temporary.cleanup()

    def run_installer(self, **env):
        QuietHandler.requests.clear()
        record = Path(self.temporary.name) / "record"
        record.unlink(missing_ok=True)
        environment = {key: value for key, value in os.environ.items() if not key.startswith("GLOWCAP_")}
        environment.update(
            GLOWCAP_RELEASES_API=f"{self.base}/releases.json",
            GLOWCAP_RELEASE_BASE_URL=self.base,
            GLOWCAP_ALLOW_INSECURE="1",
            GLOWCAP_TEST_RECORD=str(record),
            TMPDIR=self.temporary.name,
        )
        environment.update(env)
        result = subprocess.run(
            ["sh", str(INSTALLER)], env=environment, cwd=self.temporary.name, capture_output=True, text=True, timeout=20
        )
        return result, record

    def test_installs_the_newest_release_after_verifying_its_checksum(self):
        # A personal curl policy would refuse the local HTTP mirror.
        (Path(self.temporary.name) / ".curlrc").write_text('proto = "=https"\n')
        result, record = self.run_installer(CURL_HOME=self.temporary.name)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(record.read_text(), "install\n")
        self.assertIn(f"verified {ARCHIVE}", result.stdout)
        self.assertEqual(
            QuietHandler.requests,
            ["/releases.json", "/releases.json?page=2", f"/v{VERSION}/SHA256SUMS", f"/v{VERSION}/{ARCHIVE}"],
        )
        self.assertEqual(
            sorted(Path(self.temporary.name).glob("glowcap-install.*")), [], "the temporary directory is removed"
        )

    def test_incomplete_or_empty_release_discovery_refuses_before_downloading_a_product(self):
        for listing, reason in (
            ("interrupted", "could not reach the release listing"),
            ("empty", "no supported public release"),
            ("truncated", "invalid release listing"),
        ):
            with self.subTest(listing=listing):
                result, record = self.run_installer(GLOWCAP_RELEASES_API=f"{self.base}/{listing}.json")
                self.assertEqual(result.returncode, 1)
                self.assertIn(reason, result.stderr)
                self.assertFalse(record.exists())
                self.assertFalse(any("SHA256SUMS" in path for path in QuietHandler.requests))

    def test_the_installer_uses_the_release_checksum_size_limit(self):
        result, record = self.run_installer(GLOWCAP_VERSION="0.9.5")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("could not download", result.stderr)
        self.assertEqual(QuietHandler.requests, ["/v0.9.5/SHA256SUMS"])
        self.assertFalse(record.exists())

    def test_http_requires_an_explicit_test_mirror_opt_in(self):
        for version in ("", VERSION):
            with self.subTest(version=version):
                result, record = self.run_installer(GLOWCAP_VERSION=version, GLOWCAP_ALLOW_INSECURE="0")
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(QuietHandler.requests, [])
                self.assertFalse(record.exists())

    def test_refuses_a_malformed_or_duplicate_checksum_before_fetching_the_archive(self):
        for version in ("0.9.3", "0.9.4"):
            with self.subTest(version=version):
                result, record = self.run_installer(GLOWCAP_VERSION=version)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("invalid SHA256SUMS", result.stderr)
                self.assertEqual(QuietHandler.requests, [f"/v{version}/SHA256SUMS"])
                self.assertFalse(record.exists())

    def test_pins_a_version_and_forwards_install_arguments(self):
        result, record = self.run_installer(GLOWCAP_VERSION=VERSION, GLOWCAP_INSTALL_ARGS="--prefix mirror*")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(record.read_text(), "install\n--prefix\nmirror*\n")
        self.assertNotIn("/releases.json", QuietHandler.requests)

    def test_refuses_a_checksum_mismatch_before_running_the_product(self):
        result, record = self.run_installer(GLOWCAP_VERSION="0.9.1")
        self.assertEqual(result.returncode, 1)
        self.assertIn("checksum mismatch", result.stderr)
        self.assertFalse(record.exists())

    def test_plans_before_it_downloads_and_ends_with_the_path_hint(self):
        result, _ = self.run_installer(GLOWCAP_VERSION=VERSION)
        self.assertEqual(result.returncode, 0, result.stderr)
        plan = f"glowcap install: v{VERSION} for {TARGET} from {self.base}/v{VERSION}"
        lines = result.stdout.splitlines()
        self.assertIn(plan, lines)
        self.assertLess(lines.index(plan), lines.index(f"glowcap install: downloading {ARCHIVE}"))
        self.assertTrue(lines[-1].startswith("glowcap install: done."), lines[-1])
        self.assertIn("PATH", lines[-1])
        self.assertTrue(result.stdout.endswith("to your PATH.\n"), result.stdout)

    def test_a_missing_release_names_its_checksum_file_and_requests_no_archive(self):
        result, record = self.run_installer(GLOWCAP_VERSION="0.8.0")
        self.assertEqual(result.returncode, 1)
        self.assertIn("SHA256SUMS", result.stderr)
        self.assertIn("v0.8.0", result.stderr)
        self.assertIn("release may not exist", result.stderr)
        self.assertNotIn("has no product for", result.stderr)
        self.assertEqual(QuietHandler.requests, ["/v0.8.0/SHA256SUMS"])
        self.assertFalse(record.exists())

    def test_refuses_a_release_without_this_platform_before_downloading_an_archive(self):
        result, record = self.run_installer(GLOWCAP_VERSION="0.9.2")
        self.assertEqual(result.returncode, 1)
        self.assertIn(f"release v0.9.2 has no product for {TARGET}", result.stderr)
        self.assertEqual(QuietHandler.requests, ["/v0.9.2/SHA256SUMS"])
        self.assertFalse(record.exists())
        self.assertNotIn("downloading", result.stdout)

    def test_refuses_a_malformed_version_without_any_request(self):
        for version in ("latest", "0.9.1\nlatest"):
            with self.subTest(version=version):
                result, record = self.run_installer(GLOWCAP_VERSION=version)
                self.assertEqual(result.returncode, 1)
                self.assertIn("unexpected version", result.stderr)
                self.assertEqual(QuietHandler.requests, [], "nothing is downloaded for a malformed version")
                self.assertFalse(record.exists())

    def test_the_installer_is_the_documented_one_command(self):
        command = "curl -fsSL https://glowcap.org/install.sh | sh"
        for page in ("README.md", "apps/rooms/host.md", "site/content/cli.smd"):
            self.assertIn(command, (ROOT / page).read_text(), page)
        self.assertIn(
            "curl -fsSL https://glowcap.org/install.sh | GLOWCAP_VERSION={version} sh",
            (ROOT / "ci/release_notes.py").read_text(),
        )
        # The site serves the installer whether or not a page links it.
        assets = re.search(r"\.static_assets = \[([^\]]*)\]", (ROOT / "site/zine.ziggy").read_text())
        self.assertIsNotNone(assets, "site/zine.ziggy names its static assets")
        assert assets is not None
        self.assertIn('"install.sh"', [entry.strip() for entry in assets.group(1).split(",")])


if __name__ == "__main__":
    # A deadline ends this process with SIGTERM. Say where every thread stood.
    faulthandler.register(signal.SIGTERM, all_threads=True, chain=True)
    unittest.main()
