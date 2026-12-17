"""glowcap-pack: prove the extracted host product without checkout tooling.

The package check rejects missing runtimes, unsafe members, broken skill links,
and build-directory loader dependencies. The shared process proof then drives
the extracted command through rooms, DMs, listener retirement and restart.
"""

import hashlib
import json
import os
import re
import shlex
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.parse
import urllib.request
from pathlib import Path, PurePosixPath

import glowcap_host
import rooms_peer


def unpack(archive, destination):
    sums = archive.with_name("SHA256SUMS").read_text().splitlines()
    matches = [line.split()[0] for line in sums if len(line.split()) == 2 and line.split()[1] == archive.name]
    assert len(matches) == 1, "archive needs one checksum entry"
    with archive.open("rb") as content:
        assert hashlib.file_digest(content, "sha256").hexdigest() == matches[0], "checksum mismatch"
    with tarfile.open(archive, "r:gz") as source:
        seen = set()
        for member in source.getmembers():
            path = PurePosixPath(member.name)
            assert not path.is_absolute() and ".." not in path.parts, "unsafe archive path"
            assert member.isdir() or member.isfile(), "archive contains a link or special file"
            assert member.name not in seen, "duplicate archive member"
            assert not member.mode & 0o7000, "archive contains privileged mode bits"
            seen.add(member.name)
        source.extractall(destination, filter="data")


def check_skills(root):
    skills = (root / "share/glowcap/skills").resolve()
    for name in ("rooms-peer", "rooms-team"):
        assert (skills / name / "SKILL.md").is_file(), f"missing {name} skill"
    for path in skills.rglob("*.md"):
        for link in re.findall(r"\[[^\]]*\]\(([^)]+)\)", path.read_text()):
            if "://" in link or link.startswith("#"):
                continue
            target = (path.parent / link.split("#", 1)[0]).resolve()
            assert target.is_relative_to(skills), f"skill depends on checkout: {path}: {link}"
            assert target.exists(), f"broken packaged skill link: {path}: {link}"


def check_loader(root):
    root = root.resolve()
    session = root / "libexec/rooms-session"
    if sys.platform == "darwin":
        binaries = [*(root / "bin").iterdir(), *(root / "libexec").iterdir(), *(root / "lib").iterdir()]
        headers = {f"{binary}:": binary for binary in binaries}
        # Inspect the whole installation in one invocation. Tool discovery and
        # every object's metadata share one deadline, including the rpath read.
        deadline = time.monotonic() + 30
        report = subprocess.check_output(
            ["/usr/bin/otool", "-L", *map(str, binaries)], text=True, timeout=max(0, deadline - time.monotonic())
        )
        binary, seen = None, set()
        for line in report.splitlines():
            if not line.strip():
                continue
            if not line[0].isspace():
                assert line in headers and line not in seen, f"unexpected loader report: {line}"
                binary = headers[line]
                seen.add(line)
                continue
            assert binary is not None, "loader dependency without its binary"
            name = line.strip().split(" (", 1)[0]
            assert name.startswith(("@rpath/", "@loader_path/", "/usr/lib/", "/System/Library/")), report
            if name.startswith("@rpath/"):
                dependency = root / "lib" / name.removeprefix("@rpath/")
            elif name.startswith("@loader_path/"):
                dependency = binary.parent / name.removeprefix("@loader_path/")
            else:
                continue
            dependency = dependency.resolve()
            assert dependency.is_relative_to(root / "lib"), f"library escapes package: {name}"
            assert dependency.is_file(), f"missing packaged library: {name}"
        assert seen == headers.keys(), "loader report omitted a packaged binary"
        report = subprocess.check_output(
            ["/usr/bin/otool", "-l", str(session)], text=True, timeout=max(0, deadline - time.monotonic())
        )
        assert "@loader_path/../lib" in report, "missing relocatable library lookup"
    else:
        for binary in [*(root / "bin").iterdir(), *(root / "libexec").iterdir()]:
            try:
                report = subprocess.check_output(
                    ["/usr/bin/ldd", str(binary)], text=True, stderr=subprocess.STDOUT, timeout=5
                )
            except subprocess.CalledProcessError as error:
                assert "not a dynamic executable" in error.output or "statically linked" in error.output, error.output
                continue
            assert "not found" not in report, report
            for line in report.splitlines():
                if "libglowcap_" in line:
                    resolved = Path(line.split("=>", 1)[1].split(" (", 1)[0].strip()).resolve()
                    assert resolved.is_relative_to(root / "lib"), report


def check_directory_call(binary, locator, url, transport):
    command = [str(binary), "ocapn", "call"]
    arguments = ["directory", "list", "--json"]
    called = subprocess.run([*command, locator, *arguments], capture_output=True, text=True, timeout=6)
    if transport == "iroh":
        # The default directory advertises both its native iroh and sealed
        # relay doors. Generic CapTP still requires one supported transport.
        advertised = urllib.parse.urlsplit(locator)
        key, _, suffix = (advertised.hostname or "").rpartition(".")
        assert key and suffix == "id", locator
        routes = urllib.parse.parse_qs(advertised.query)["via"]
        assert len(routes) == 1, locator
        doors = {urllib.parse.urlsplit(door).hostname: door for door in routes[0].split("|")}
        # The sealed door is named by the sealed name, which begins with the key.
        relay = [host for host in doors if host.endswith(".noise-relay")]
        assert len(relay) == 1 and len(relay[0]) == 128 + len(".noise-relay"), locator
        assert relay[0].startswith(key) and set(doors) == {f"{key}.iroh", relay[0]}, locator
        assert called.returncode == 4 and "transport 'id' is not available here" in called.stderr, called.stderr
        called = subprocess.run(
            [*command, doors[relay[0]], *arguments],
            capture_output=True,
            text=True,
            timeout=6,
            env={**os.environ, "GLOWCAP_RENDEZVOUS": url.replace("http:", "ws:", 1) + "/relay"},
        )
    assert called.returncode == 0, (called.returncode, called.stdout, called.stderr)
    assert json.loads(called.stdout) == {"ok": True, "value_kind": "list"}, called.stdout


def check_web(root, scratch, transport="iroh", executable=None):
    binary = executable or root / "bin/glowcap"
    front = [str(binary), "apps", "rooms"]
    with (Path(scratch) / "web.log").open("w+") as log:
        listener = ["--reachability", "direct"] if transport == "iroh" else ["--transport", transport, "--port", "0"]
        child = subprocess.Popen(
            [*front, "serve", "--http-port", "0", *listener],
            stdout=log,
            stderr=log,
            env={**os.environ, "GLOWCAP_ROOMS_SERVER_BIN": str(Path(scratch) / "unrelated-server")},
        )
        try:
            deadline = time.monotonic() + 10
            url = None
            while time.monotonic() < deadline:
                log.seek(0)
                output = log.read()
                match = re.search(r"web ui\s+(http://localhost:\d+)", output)
                if match:
                    url = match[1]
                    break
                assert child.poll() is None, output
                time.sleep(0.05)
            assert url, "web readiness deadline"
            subprocess.run([*front, "status", "--url", url], check=True, capture_output=True, timeout=6)
            locator = subprocess.check_output([*front, "locator", "--url", url], text=True, timeout=6).strip()
            assert locator.startswith("ocapn://"), locator
            check_directory_call(binary, locator, url, transport)
            revision = subprocess.check_output([*front, "revision", "--url", url], text=True, timeout=6).strip()
            assets_root = root / "share/glowcap/rooms"
            assert revision == (assets_root / "revision").read_text().strip()
            assert (
                json.loads((root / "share/glowcap/release.json").read_text())["browser"]
                == (assets_root / "source.version").read_text().strip()
            )
            with urllib.request.urlopen(url, timeout=5) as response:
                html = response.read().decode()
                assert response.status == 200 and "<html" in html
            assets = re.findall(r'(?:src|href)\s*=\s*"([^"#]+)"', html)
            assert any(".js" in asset for asset in assets), "page has no application script"
            for asset in assets:
                target = urllib.parse.urljoin(url, asset)
                assert target.startswith(url + "/"), "page depends on an external asset"
                with urllib.request.urlopen(target, timeout=5) as response:
                    assert response.status == 200 and response.read(), asset
            assert (Path(scratch) / ".local/state/glowcap/rooms").is_dir(), "default state is not durable"
        finally:
            child.terminate()
            child.wait(timeout=10)
        assert child.returncode == 0, "web did not retire cleanly"


def check_installation(root, scratch):
    link = Path(scratch) / "glowcap"
    link.symlink_to(root / "bin/glowcap")
    path = subprocess.check_output([str(link), "apps", "rooms", "skills"], text=True, timeout=5).strip()
    assert Path(path).resolve() == (root / "share/glowcap/skills").resolve()
    # A broken installation cannot silently borrow a different version from
    # bin or PATH. Only this disposable extracted fixture is damaged.
    runtime = root / "libexec/rooms-session"
    held = runtime.with_suffix(".held")
    fallback = root / "bin/rooms-session"
    runtime.rename(held)
    try:
        fallback.write_text("#!/bin/sh\nexit 99\n")
        fallback.chmod(0o700)
        result = subprocess.run(
            [str(link), "apps", "rooms", "session", "status", "--dir", str(Path(scratch) / "unused")],
            capture_output=True,
            text=True,
            timeout=5,
            env={**os.environ, "PATH": str(root / "bin") + ":" + os.environ["PATH"]},
        )
        assert result.returncode not in (0, 99) and "missing installed runtime" in result.stderr, result
    finally:
        fallback.unlink()
        held.rename(runtime)


def check_completion(root):
    # The consumer needs no shell to run Rooms. Bash is the release test driver
    # here, exercising the emitted completion with only builtins and an empty PATH.
    script = subprocess.check_output([str(root / "bin/glowcap"), "completion", "bash"], text=True, timeout=5)
    for arguments in ("", "--dir /tmp/me", "--dir=rooms", "--dir session"):
        proof = (
            script
            + f"""\nCOMP_WORDS=(glowcap apps rooms session listen {arguments} --)
COMP_CWORD=$((${{#COMP_WORDS[@]}}-1))
_glowcap
printf '%s\\n' "${{COMPREPLY[@]}}"
"""
        )
        result = subprocess.check_output(["/bin/bash", "-c", proof], text=True, timeout=5)
        assert set(result.splitlines()) == {"--dir", "--help"}, (arguments, result)
    proof = script + "\n_glowcap_path --identity apps ocapn dial --repl ocapn://locator\n"
    assert subprocess.check_output(["/bin/bash", "-c", proof], text=True, timeout=5).strip() == "ocapn dial"


def check_command_refusal(root, scratch):
    front = [str(root / "bin/glowcap"), "apps", "rooms"]
    state = str(Path(scratch) / "refused-state")
    for args, reason in (
        (["directory", "serve", "--state", state, "--transport", "invalid"], "transport must be"),
        (["archive", "serve", "--state", state, "--transport", "invalid"], "transport must be"),
        (["session", "serve", "--dir", state, "--transport", "invalid"], "transport must be"),
        (["bot", "status"], "--dir is required"),
        (["session", "access", "issue", "--dir", state, "--label", "x", "--rights", "root"], "--rights must be"),
        (["irc", "serve", "--directory", "not-a-locator"], "--directory must name"),
        (["irc", "bridge", "--irc-realname", "bridge bot; admin: alice", "--mode", "invalid"], "--mode must be"),
    ):
        result = subprocess.run([*front, *args], capture_output=True, text=True, timeout=5)
        assert result.returncode != 0 and result.stderr, args
        assert reason in result.stderr, (args, result.stderr)
        assert "missing installed runtime" not in result.stderr, result.stderr
        assert not Path(state).exists(), "refused options acquired state"


def check_bot_turn_commands(root, bot_source):
    # The installed CLI must reach the turn handler for every advertised action.
    prompt = (
        (bot_source / "system.txt")
        .read_text()
        .replace("{scheduled_check_in}", (bot_source / "prompt/scheduled_check_in.txt").read_text().rstrip())
        .replace("{background}", (bot_source / "prompt/background.txt").read_text().rstrip())
    )
    examples = re.findall(r"^ +\{glowcap\} apps rooms bot (.+)$", prompt, re.MULTILINE)
    assert examples, "the bot's prompt advertised no commands"
    commands = [shlex.split(example.partition(" [")[0]) for example in examples]
    # An absolute due time is an alternative for both kinds of timer.
    due = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() + 1200))
    for verb, payload in (("remind", "--text"), ("schedule", "--task")):
        assert any(cmd[0] == verb and "--in" in cmd for cmd in commands), f"the prompt lacks a relative {verb} example"
        commands.append([verb, "--id", "build-check", "--at", due, payload, "Check the build."])
    for command in commands:
        result = subprocess.run(
            [str(root / "bin/glowcap"), "apps", "rooms", "bot", *command], capture_output=True, text=True, timeout=5
        )
        reason = (
            "outside a bot turn, pass --dir and --conversation"
            if command[0] in {"reminders", "cancel-reminder"}
            else "only during a bot's turn"
        )
        assert result.returncode == 1 and reason in result.stderr, (command, result)
        error = json.loads(result.stdout)["error"]
        assert error["class"] == "invalid" and reason in error["message"], (command, error)


def check_source_installation(root, launcher):
    with tempfile.TemporaryDirectory(prefix="glowcap-install-", dir="/tmp") as scratch:
        # The checkout launcher needs shell utilities, but no host compiler or
        # repository cwd. The installed product proof separately uses empty PATH.
        os.environ.clear()
        os.environ.update(PATH="/usr/bin:/bin", HOME=scratch)
        # Exercise the ordinary launcher with no override. The complete product
        # exists; even while this proof owns the build lease, client operations
        # must not invoke the builder or depend on a running devcontainer.
        os.chdir(scratch)
        check_web(root, scratch, executable=launcher)
        assert (root / "share/glowcap/DEPENDENCY-NOTICES.txt").stat().st_size > 0, "missing dependency notices"
        check_skills(root)
        check_completion(root)
        check_bot_turn_commands(root, launcher.parent / "apps/rooms/rust/product/src/bin/rooms-bot")
        rooms_peer.main(launcher.parent, transport="iroh")
        print("glowcap-install-test: checkout launcher serves Rooms; installed sessions, skills and completion passed")


def main():
    if len(sys.argv) == 4 and sys.argv[1] == "--installed":
        return check_source_installation(Path(sys.argv[2]).resolve(), Path(sys.argv[3]).resolve())
    if len(sys.argv) != 2:
        raise SystemExit("usage: glowcap_release.py TARBALL | --installed PREFIX CHECKOUT_LAUNCHER")
    archive = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory(prefix="glowcap-release-", dir="/tmp") as scratch:
        root = Path(scratch) / "installation with spaces"
        root.mkdir()
        unpack(archive, root)
        installed = glowcap_host.installation(root, Path(scratch))
        glowcap_host.lifecycle(glowcap_host.Deployment(installed, Path(scratch)), root)
        root = installed.resolve().parent.parent
        assert sorted(path.name for path in (root / "bin").iterdir()) == ["glowcap"]
        private = sorted(
            (
                "rooms-server",
                "rooms-session",
                "rooms-bot",
                "rooms-web",
                "rooms-chat",
                "rooms-archive",
                "rooms-irc-server",
                "rooms-irc-bridge",
            )
        )
        # Exactly these ship, so a test-only program such as the bot's fake
        # coding agent never reaches a release.
        shipped = sorted(path.name for path in (root / "libexec").iterdir())
        assert shipped == private, f"libexec holds {shipped}, expected {private}"
        for name in private:
            assert os.access(root / "libexec" / name, os.X_OK), f"missing private executable {name}"
        for name in ("README.md", "PROVENANCE.md", "LICENSE-APACHE", "LICENSE-THIRD-PARTY"):
            assert (root / name).is_file(), f"missing {name}"
        assert (root / "share/glowcap/DEPENDENCY-NOTICES.txt").stat().st_size > 0, "missing dependency notices"
        check_skills(root)
        # No compiler, package resolver, loader override, or repository env is
        # needed by a consumer. Python and the directory are test drivers only.
        os.environ.clear()
        empty_path = Path(scratch) / "empty-path"
        empty_path.mkdir()
        os.environ.update(PATH=str(empty_path), HOME=scratch)
        os.chdir(scratch)
        check_loader(root)
        check_installation(root, scratch)
        check_completion(root)
        check_command_refusal(root, scratch)
        for command in (
            [],
            ["apps", "rooms"],
            ["apps", "rooms", "session"],
            ["apps", "rooms", "session", "access"],
            ["apps", "rooms", "bot"],
            ["apps", "rooms", "team"],
            ["apps", "rooms", "irc", "bridge"],
            ["apps", "rooms", "irc", "serve"],
        ):
            subprocess.run([str(root / "bin/glowcap"), *command, "--help"], check=True, capture_output=True, timeout=5)
        check_web(root, scratch)
        check_web(root, scratch, transport="tcp")
        rooms_peer.main(root / "bin", transport="iroh")
        print(
            "glowcap-pack: extracted CLI, browser serving, skills, HTTP bootstrap, iroh, rooms, DMs and restart passed"
        )


if __name__ == "__main__":
    main()
