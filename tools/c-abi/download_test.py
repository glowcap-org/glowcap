"""Exercise production curl downloaders for the check and bindings gates.

A local HTTP mirror supplies valid archives. A poisoned curl configuration
adds a header that makes the mirror refuse requests. Each loader must ignore
that configuration and install exactly the checked payload. No SDK is needed.
"""

import functools
import hashlib
import io
import json
import os
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools/check"))
from loopback_http import LoopbackHTTPServer  # noqa: E402


def direct_downloaders(case, work, env, url, destination, *, stall_seconds):
    """Return one command per binding that calls its production downloader on `url`."""
    racket = work / "download.rkt"
    racket.write_text(f"""#lang racket/base
(require racket/system (submod (file {json.dumps(str(ROOT / "bindings/racket/private/lib-resolve.rkt"))}) download-test-support))
(unless (curl-download (find-executable-path "curl") {json.dumps(url)}
                       (string->path {json.dumps(str(destination))}) "glowcap-test" 1048576 {stall_seconds})
  (exit 1))
""")
    rust = work / "download.rs"
    rust.write_text(f"""#[path = {json.dumps(str(ROOT / "bindings/rust/release_download.rs"))}]
mod release_download;
fn main() {{
    let args: Vec<String> = std::env::args().collect();
    let done = release_download::download(&args[1], std::path::Path::new(&args[2]),
                                          "glowcap-test", 1048576, {stall_seconds}, &[]).unwrap();
    std::process::exit(if done {{ 0 }} else {{ 1 }});
}}
""")
    binary = work / "rust-download"
    compiled = subprocess.run(
        ["rustc", str(rust), "-o", str(binary)], cwd=ROOT, env=env, capture_output=True, text=True, timeout=15
    )
    case.assertEqual(compiled.returncode, 0, compiled.stderr)
    typescript = f"""
import {{ curlDownload }} from "./bindings/ts/runtime/internal/ffi/load.ts";
if (!curlDownload(Deno.args[0], Deno.args[1], "glowcap-test", 1048576, {stall_seconds})) Deno.exit(1);
"""
    python = f"""
import pathlib, runpy, sys
loader = runpy.run_path("bindings/python/glowcap/_lib_resolve.py")
try:
    loader["_download"](sys.argv[1], pathlib.Path(sys.argv[2]), max_bytes=1048576,
                        stall_seconds={stall_seconds}, user_agent="glowcap-test")
except OSError:
    sys.exit(1)
"""
    return {
        "typescript": ["deno", "eval", typescript, url, str(destination)],
        "racket": ["racket", str(racket)],
        "rust": [str(binary), url, str(destination)],
        "python": [sys.executable, "-c", python, url, str(destination)],
    }


class DownloadPolicy(unittest.TestCase):
    def test_shell_and_typescript_skip_an_unconfigured_cache(self):
        with tempfile.TemporaryDirectory() as temporary:
            work = Path(temporary)
            scratch = work / "tmp"
            scratch.mkdir()
            env = dict(os.environ)
            for name in (
                "GLOWCAP_LIB_DIR",
                "GLOWCAP_CACHE_DIR",
                "HOME",
                "USERPROFILE",
                "XDG_CACHE_HOME",
                "GLOWCAP_SKIP_DOWNLOAD",
            ):
                env.pop(name, None)
            env.update(
                TMPDIR=str(scratch),
                GLOWCAP_STRICT="1",
                GLOWCAP_DOWNLOAD="1",
                GLOWCAP_RELEASE_BASE_URL="unconfigured:",
                DENO_DIR=str(work / "deno"),
            )
            shell = subprocess.run(
                ["sh", str(ROOT / "tools/c-abi/fetch-c-abi.sh"), "--version", "0.1.0", "--target", "x86_64-linux"],
                cwd=temporary,
                env=env,
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertNotEqual(shell.returncode, 0)
            self.assertIn("set GLOWCAP_CACHE_DIR", shell.stderr)
            for skip in ("0", "1"):
                result = subprocess.run(
                    [
                        "deno",
                        "eval",
                        'import {libPath} from "./bindings/ts/runtime/internal/ffi/load.ts"; console.log(libPath("glowcap_ocapn"));',
                    ],
                    cwd=ROOT,
                    env=dict(env, GLOWCAP_SKIP_DOWNLOAD=skip),
                    capture_output=True,
                    text=True,
                    timeout=10,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn(temporary, result.stdout)
            self.assertEqual(list(scratch.iterdir()), [])

    def test_killed_writer_yields_one_verified_installation_to_two_bindings(self):
        marker = "libglowcap_ocapn.dylib" if sys.platform == "darwin" else "libglowcap_ocapn.so"
        payload = b"complete library"
        stream = io.BytesIO()
        with tarfile.open(fileobj=stream, mode="w:gz") as archive:
            member = tarfile.TarInfo(f"lib/{marker}")
            member.size = len(payload)
            archive.addfile(member, io.BytesIO(payload))
        content = stream.getvalue()
        requests = []
        verifying = threading.Event()
        release = threading.Event()

        class Mirror(BaseHTTPRequestHandler):
            def do_GET(self):
                name = self.path.split("/")[-1]
                requests.append(name)
                if len(requests) == 2:
                    verifying.set()
                    release.wait(15)
                    return
                self.send_response(200)
                self.end_headers()
                if name == "SHA256SUMS":
                    self.wfile.write(f"{hashlib.sha256(content).hexdigest()}  {requests[0]}\n".encode())
                else:
                    self.wfile.write(content)

            def log_message(self, *_):
                pass

        # Signal only after the real kernel lock refused a waiter. Starting
        # a subprocess alone would leave a race with killing the writer.
        python = """
import fcntl, pathlib, runpy
lock = fcntl.flock
def acquire(file, flags):
    try:
        return lock(file, flags)
    except BlockingIOError:
        pathlib.Path(file.name).with_name("python-waiting").touch()
        raise
fcntl.flock = acquire
loader = runpy.run_path("bindings/python/glowcap/_lib_resolve.py")
print(loader["_lib_path"]("glowcap_ocapn"))
"""
        deno = """
import { libPath } from "./bindings/ts/runtime/internal/ffi/load.ts";
const acquire = Deno.FsFile.prototype.tryLockSync;
Deno.FsFile.prototype.tryLockSync = function(exclusive) {
    const ok = acquire.call(this, exclusive);
    if (!ok) Deno.writeTextFileSync(Deno.env.get("GLOWCAP_CACHE_DIR") + "/deno-waiting", "");
    return ok;
};
console.log(libPath("glowcap_ocapn"));
"""
        with tempfile.TemporaryDirectory() as temporary, LoopbackHTTPServer(Mirror) as server:
            cache = Path(temporary)
            env = dict(
                os.environ,
                GLOWCAP_CACHE_DIR=temporary,
                GLOWCAP_DOWNLOAD="1",
                GLOWCAP_STRICT="1",
                GLOWCAP_ALLOW_INSECURE="1",
                GLOWCAP_RELEASE_BASE_URL=f"http://127.0.0.1:{server.server_port}",
                NO_PROXY="127.0.0.1",
                no_proxy="127.0.0.1",
            )
            env.pop("GLOWCAP_LIB_DIR", None)
            readers = []
            thread = threading.Thread(target=server.serve_forever, args=(0.02,))
            thread.start()
            try:
                with subprocess.Popen([sys.executable, "-c", python], cwd=ROOT, env=env) as writer:
                    try:
                        self.assertTrue(verifying.wait(8), requests)
                        root = next(cache.glob("*/*/.install.lock")).parent
                        for command in ([sys.executable, "-c", python], ["deno", "eval", deno]):
                            readers.append(
                                subprocess.Popen(command, cwd=ROOT, env=env, stdout=subprocess.PIPE, text=True)
                            )
                        deadline = time.monotonic() + 8
                        for signal in (root / "python-waiting", cache / "deno-waiting"):
                            while not signal.exists():
                                self.assertTrue(all(p.poll() is None for p in readers), signal)
                                self.assertLess(time.monotonic(), deadline, signal)
                                time.sleep(0.02)
                        self.assertEqual(len(requests), 2)
                        self.assertFalse((root / "lib").exists())
                    finally:
                        writer.kill()
                        writer.wait(timeout=3)
                        release.set()
                for reader in readers:
                    output, _ = reader.communicate(timeout=8)
                    self.assertEqual(reader.returncode, 0)
                    self.assertEqual(Path(output.strip()), root / "lib" / marker)
                self.assertEqual(requests, [requests[0], "SHA256SUMS"] * 2)
                self.assertEqual((root / "lib" / marker).read_bytes(), payload)
                self.assertFalse((root / ".incoming").exists())
            finally:
                for reader in readers:
                    reader.kill()
                    reader.communicate(timeout=3)
                server.shutdown()
                thread.join(timeout=2)

    def test_curl_configuration_cannot_change_release_requests(self):
        payload = b"checked release library\n"
        stream = io.BytesIO()
        with tarfile.open(fileobj=stream, mode="w:gz") as archive:
            member = tarfile.TarInfo("lib/libglowcap_ocapn.a")
            member.size = len(payload)
            archive.addfile(member, io.BytesIO(payload))
        content = stream.getvalue()
        name = "glowcap-c-v0.1.0-x86_64-linux.tar.gz"
        sums = f"{hashlib.sha256(content).hexdigest()}  {name}\n".encode()
        requests = []

        class Mirror(BaseHTTPRequestHandler):
            def do_GET(self):
                poisoned = self.headers.get("X-Untrusted-Curl-Config") is not None
                requests.append((self.path, poisoned))
                self.send_response(403 if poisoned else 200)
                self.end_headers()
                self.wfile.write(sums if self.path.endswith("/SHA256SUMS") else content)

            def log_message(self, *_):
                pass

        server = LoopbackHTTPServer(Mirror)
        thread = threading.Thread(target=functools.partial(server.serve_forever, poll_interval=0.01))
        thread.start()
        try:
            with tempfile.TemporaryDirectory(prefix="glowcap-download-") as temporary:
                work = Path(temporary)
                config = work / "curl-config"
                config.mkdir()
                (config / ".curlrc").write_text('header = "X-Untrusted-Curl-Config: injected"\n')
                env = dict(
                    os.environ,
                    CURL_HOME=str(config),
                    GLOWCAP_ALLOW_INSECURE="1",
                    NO_PROXY="127.0.0.1",
                    no_proxy="127.0.0.1",
                )
                url = f"http://127.0.0.1:{server.server_port}/v0.1.0/{name}"

                def run(args, **kwargs):
                    return subprocess.run(args, cwd=ROOT, env=env, capture_output=True, text=True, timeout=15, **kwargs)

                # Prove the injected configuration reaches real curl before
                # expecting production downloaders to suppress it.
                response = run(["curl", "-fsS", url])
                self.assertNotEqual(response.returncode, 0)
                self.assertTrue(requests[-1][1])
                requests.clear()

                # A mirror path is one URL, even when curl could expand it.
                url = url.replace("/v0.1.0/", "/[1-2]/v0.1.0/")
                commands = {}
                cache = work / "cache"
                shell_env = dict(
                    env,
                    GLOWCAP_DOWNLOAD="1",
                    GLOWCAP_SKIP_DOWNLOAD="0",
                    GLOWCAP_STRICT="1",
                    GLOWCAP_CACHE_DIR=str(cache),
                    GLOWCAP_REPO_ROOT=str(ROOT),
                    GLOWCAP_RELEASE_BASE_URL=url.rsplit("/v0.1.0/", 1)[0],
                )
                commands["shell"] = (
                    ["sh", "tools/c-abi/fetch-c-abi.sh", "--version", "0.1.0", "--target", "x86_64-linux"],
                    shell_env,
                    cache / "0.1.0/x86_64-linux/lib/libglowcap_ocapn.a",
                    payload,
                )

                destination = work / "download"
                for port, args in direct_downloaders(self, work, env, url, destination, stall_seconds=5).items():
                    commands[port] = (args, env, destination, content)
                for port, (args, environment, output, expected) in commands.items():
                    with self.subTest(port=port):
                        requests.clear()
                        if output.exists():
                            output.unlink()
                        result = subprocess.run(
                            args, cwd=ROOT, env=environment, capture_output=True, text=True, timeout=15
                        )
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertEqual(output.read_bytes(), expected)
                        paths = [f"/[1-2]/v0.1.0/{name}"]
                        if port == "shell":
                            paths.append("/[1-2]/v0.1.0/SHA256SUMS")
                        self.assertEqual(requests, [(path, False) for path in paths])
        finally:
            server.shutdown()
            thread.join(timeout=2)
            server.server_close()

    def test_a_silent_mirror_ends_every_download(self):
        release = threading.Event()
        requests = []

        class Silent(BaseHTTPRequestHandler):
            def do_GET(self):
                # Promise a body and never send it.
                requests.append(self.path)
                self.send_response(200)
                self.send_header("Content-Length", "1024")
                self.end_headers()
                self.wfile.flush()
                release.wait()

            def log_message(self, *_):
                pass

        server = LoopbackHTTPServer(Silent)
        server.daemon_threads = True
        thread = threading.Thread(target=functools.partial(server.serve_forever, poll_interval=0.01))
        thread.start()
        running = {}
        try:
            with tempfile.TemporaryDirectory(prefix="glowcap-stall-") as temporary:
                work = Path(temporary)
                env = dict(os.environ, GLOWCAP_ALLOW_INSECURE="1", NO_PROXY="127.0.0.1", no_proxy="127.0.0.1")
                base = f"http://127.0.0.1:{server.server_port}"
                commands = {
                    port: (args, env)
                    for port, args in direct_downloaders(
                        self, work, env, f"{base}/archive", work / "download", stall_seconds=1
                    ).items()
                }
                # The shell front reads its limit from the contract, so it gets a checkout whose contract is short.
                checkout = work / "checkout"
                (checkout / "bindings").mkdir(parents=True)
                contract = json.loads((ROOT / "bindings/c-abi-resolve.json").read_text())
                (checkout / "bindings/c-abi-resolve.json").write_text(json.dumps(dict(contract, stall_seconds=1)))
                installer = (ROOT / "site/assets/install.sh").read_text()
                limit = f"stall_seconds={contract['stall_seconds']}\n"
                self.assertIn(limit, installer)
                standalone = work / "install.sh"
                standalone.write_text(installer.replace(limit, "stall_seconds=1\n", 1))
                commands["installer"] = (
                    ["sh", str(standalone)],
                    dict(env, GLOWCAP_VERSION="0.1.0", GLOWCAP_RELEASE_BASE_URL=base, TMPDIR=str(work)),
                )
                commands["shell"] = (
                    ["sh", "tools/c-abi/fetch-c-abi.sh", "--version", "0.1.0", "--target", "x86_64-linux"],
                    dict(
                        env,
                        GLOWCAP_DOWNLOAD="1",
                        GLOWCAP_SKIP_DOWNLOAD="0",
                        GLOWCAP_STRICT="1",
                        GLOWCAP_CACHE_DIR=str(work / "cache"),
                        GLOWCAP_REPO_ROOT=str(checkout),
                        GLOWCAP_RELEASE_BASE_URL=base,
                    ),
                )
                for port, (args, environment) in commands.items():
                    running[port] = subprocess.Popen(
                        args, cwd=ROOT, env=environment, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
                    )
                for port, process in running.items():
                    with self.subTest(port=port):
                        try:
                            self.assertNotEqual(process.wait(timeout=10), 0)
                        except subprocess.TimeoutExpired:
                            self.fail("the download waited on a silent server")
                # Each downloader reached the server, so each refusal is the stall and nothing earlier.
                self.assertEqual(len(requests), len(commands), requests)
        finally:
            for process in running.values():
                process.kill()
                process.wait(timeout=3)
            release.set()
            server.shutdown()
            thread.join(timeout=2)
            server.server_close()


if __name__ == "__main__":
    unittest.main()
