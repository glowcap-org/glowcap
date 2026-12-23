"""Build one release host's archives on the runner, outside the devcontainer.

Called by release.yml's `archives` job from the checkout root, after the pinned
Zig, Rust, Python, and Deno are installed. macOS hosts cannot run the
devcontainer, so these are the steps its image would otherwise own:

    release_build.py browser-compiler   add the wasm32 target and install the
                                        wasm-bindgen CLI at the version the
                                        Rooms lockfile holds
    release_build.py archives TARGET    build the C SDK and product archives
                                        for TARGET; a macOS target links
                                        against the SDK xcrun names
    release_build.py browser-archives   build the browser bundle and
                                        WebAssembly library archives
    release_build.py browser-proof      install the pinned Playwright Chromium
                                        and prove the archives already built
                                        in it, without packing them again
    release_build.py report RUNNER      write the digest of what this leg
                                        stores to GITHUB_OUTPUT, under the
                                        output named for RUNNER
    release_build.py stored DIR RUNNER  refuse a downloaded artifact that is
                                        not what RUNNER's leg reported in the
                                        STORED outputs

Each command runs under its own deadline inside the job's, and a failure exits
with the failing command's status and a `release-build:` line.
"""

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
QUICK = 60
INSTALL = 900
BUILD = 3600
# What an archives leg stores, relative to zig-out/. release.yml uploads these paths.
STORED = (
    "release/*.tar.gz",
    "release/SHA256SUMS",
    "glowcap-release/*.tar.gz",
    "portable-release/*.tar.gz",
    "glowcap-release/SHA256SUMS",
    "portable-release/SHA256SUMS",
)


def run(*command, timeout, env=None, capture=False):
    return subprocess.run(
        command, cwd=ROOT, env=env, check=True, text=True, timeout=timeout, stdout=subprocess.PIPE if capture else None
    ).stdout


def pin(name):
    """A version .devcontainer/pins.sh declares, read the way every workflow reads it: by sourcing the file."""
    value = run("bash", "-c", f'source .devcontainer/pins.sh && printf %s "${{{name}}}"', timeout=QUICK, capture=True)
    if not value:
        raise ValueError(f".devcontainer/pins.sh declares no {name}")
    return value


def browser_compiler():
    run("rustup", "target", "add", "wasm32-unknown-unknown", timeout=INSTALL)
    version = run(sys.executable, ".devcontainer/image/rooms-toolchain-version.py", timeout=QUICK, capture=True).strip()
    run("cargo", "install", "wasm-bindgen-cli", "--version", version, "--locked", timeout=INSTALL)


def archives(target):
    environment = dict(os.environ)
    if "-macos" in target:
        sdk = run("xcrun", "--sdk", "macosx", "--show-sdk-path", timeout=QUICK, capture=True).strip()
        if not sdk:
            raise ValueError("xcrun named no macOS SDK")
        environment["SDKROOT"] = sdk
    run(
        "zig",
        "build",
        "-Doptimize=safe",
        "c-sdk-pack",
        "glowcap-pack",
        "-Dcpu=baseline",
        f"-Dtarget={target}",
        timeout=BUILD,
        env=environment,
    )


def browser_archives():
    run("zig", "build", "portable-pack", timeout=BUILD)


def browser_proof():
    run(
        "npx", "--yes", f"playwright@{pin('PLAYWRIGHT_VERSION')}", "install", "--with-deps", "chromium", timeout=INSTALL
    )
    run("zig", "build", "portable-package-proof", timeout=BUILD)


def output_name(runner):
    """The job output a leg reports under. An output name holds no dot."""
    return re.sub(r"[^a-z0-9]", "_", runner)


def digest_of(root, files):
    """One digest over the name and bytes of every file, so an added, missing, moved, or changed file changes it."""
    lines = []
    for path in files:
        with path.open("rb") as file:
            lines.append(f"{hashlib.file_digest(file, 'sha256').hexdigest()}  {path.relative_to(root).as_posix()}\n")
    return hashlib.sha256("".join(sorted(lines)).encode()).hexdigest()


def report(runner):
    root = ROOT / "zig-out"
    files = [path for pattern in STORED for path in root.glob(pattern)]
    if not files:
        raise ValueError("this leg built no archive to store")
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        output.write(f"{output_name(runner)}={digest_of(root, files)}\n")


def stored(directory, runner):
    """Refuse a downloaded artifact that is not what its leg reported.

    Any job of the run can replace a stored artifact. The digest arrives as
    the leg's own output, which no other job can write.
    """
    reported = json.loads(os.environ.get("STORED") or "{}").get(output_name(runner))
    files = [path for path in directory.rglob("*") if path.is_file()]
    if not reported or digest_of(directory, files) != reported:
        raise ValueError(f"{directory} is not what the {runner} archives leg stored")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("browser-compiler")
    commands.add_parser("archives").add_argument("target")
    commands.add_parser("browser-archives")
    commands.add_parser("browser-proof")
    commands.add_parser("report").add_argument("runner")
    checking = commands.add_parser("stored")
    checking.add_argument("directory", type=Path)
    checking.add_argument("runner")
    args = parser.parse_args(argv)
    try:
        if args.command == "browser-compiler":
            browser_compiler()
        elif args.command == "archives":
            archives(args.target)
        elif args.command == "browser-archives":
            browser_archives()
        elif args.command == "report":
            report(args.runner)
        elif args.command == "stored":
            stored(args.directory, args.runner)
        else:
            browser_proof()
    except subprocess.CalledProcessError as error:
        print(f"release-build: {error.cmd[0]} exited {error.returncode}", file=sys.stderr)
        return error.returncode
    except subprocess.TimeoutExpired as error:
        print(f"release-build: {error.cmd[0]} gave no result in {error.timeout} s", file=sys.stderr)
        return 124
    except (OSError, ValueError) as error:
        print(f"release-build: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
