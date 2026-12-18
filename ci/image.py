"""Prepare one CI toolchain image, start a consumer, or free runner disk.

Called by the CI workflows at the checkout root. Requires
Docker and the pinned Dev Containers CLI. Registry writes require --publish;
only cross-job transfers of unpublished images need an archive in RUNNER_TEMP. Outputs go to
GITHUB_OUTPUT. Subprocess failures stop the job; workflow timeouts bound builds.
A refused registry sign-in, pull, or push is tried again (ci/registry.py) before
it stops the job.

    image.py login                   sign in to the image registry as GITHUB_ACTOR with
                                     GH_TOKEN on stdin; refused when either is unset
    image.py reclaim [--need-gb N]   free hosted-runner disk before the image lands
    image.py prepare --publish true|false --start true|false   prepare for this job or for other jobs
    image.py start IMAGE             start the prepared devcontainer
"""

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
from pathlib import Path

import registry

ROOT = Path(__file__).resolve().parents[1]

# SDKs the disposable hosted runner ships for other ecosystems. Every product
# tool comes from the devcontainer. The runner's node, python3, docker, and
# git stay, because the Dev Containers CLI and the workflow steps run on them,
# and the hosted toolcache keeps its Python and Node trees for setup-python.
RUNNER_SDKS = (
    "/usr/share/dotnet",
    "/usr/local/lib/android",
    "/opt/ghc",
    "/usr/local/.ghcup",
    "/opt/hostedtoolcache/CodeQL",
    "/opt/hostedtoolcache/go",
    "/opt/hostedtoolcache/Ruby",
    "/opt/hostedtoolcache/PyPy",
    "/usr/share/swift",
    "/usr/lib/jvm",
    "/usr/share/miniconda",
    "/usr/local/share/powershell",
    "/usr/local/share/chromium",
    "/opt/az",
    "/usr/local/aws-cli",
    "/usr/local/aws-sam-cli",
    "/usr/lib/google-cloud-sdk",
    "/usr/share/kotlinc",
)


# Bounds for one command, each well inside its job's deadline, so a hung
# registry or daemon fails as that command rather than as the whole job.
QUICK = 120
TRANSFER = 900
BUILD = 2400


def run(*args, timeout, capture=False, stdin=None):
    return subprocess.run(
        args, cwd=ROOT, check=True, text=True, input=stdin, stdout=subprocess.PIPE if capture else None, timeout=timeout
    ).stdout


def reclaim(need_gb):
    """Remove the runner's SDKs and images when the root filesystem has less
    free space than a job needs. Removal takes minutes, so the default is
    several times what a compile or test job adds, restored state and the
    container image included."""
    free_gb = shutil.disk_usage("/").free // 1_000_000_000
    if free_gb >= need_gb:
        print(f"{free_gb} GB free of the {need_gb} GB a job needs; keeping the runner's SDKs.")
        return
    print(f"{free_gb} GB free of the {need_gb} GB a job needs; removing the runner's SDKs.")
    run("sudo", "rm", "-rf", *RUNNER_SDKS, *map(str, Path("/usr/local").glob("julia*")), timeout=TRANSFER)
    run("docker", "image", "prune", "--all", "--force", timeout=TRANSFER)
    print(f"{shutil.disk_usage('/').free // 1_000_000_000} GB free now.")


def login():
    """Sign in to the image registry as the workflow's actor with its token."""
    token = os.environ.get("GH_TOKEN")
    actor = os.environ.get("GITHUB_ACTOR")
    if not token or not actor:
        raise ValueError("registry sign-in requires GH_TOKEN and GITHUB_ACTOR")
    registry.retried(
        "Registry sign-in",
        lambda: run(
            "docker", "login", registry.HOST, "--username", actor, "--password-stdin", timeout=QUICK, stdin=token
        ),
    )


def pull(image):
    """Pull one image by its immutable digest."""
    registry.retried("Pull", lambda: run("docker", "pull", image, timeout=TRANSFER))


def push(tag):
    """Push one tag whose content this run already fixed."""
    registry.retried("Push", lambda: run("docker", "push", tag, timeout=TRANSFER))


def fingerprint():
    # Conservative input set: includes new tracked installers and configuration,
    # excludes generated host state. Content, names, modes and architecture count.
    paths = run(
        "git",
        "ls-files",
        "-s",
        "-z",
        "--",
        ".devcontainer",
        ".dockerignore",
        "apps/rooms/rust/Cargo.lock",
        capture=True,
        timeout=QUICK,
    )
    digest = hashlib.sha256(b"glowcap-ci-image-v1\0linux/amd64\0")
    for entry in paths.split("\0"):
        if not entry:
            continue
        metadata, name = entry.split("\t", 1)
        digest.update(metadata.split()[0].encode() + b"\0" + name.encode() + b"\0")
        digest.update((ROOT / name).read_bytes())
        digest.update(b"\0")
    return digest.hexdigest()


def output(**values):
    with open(os.environ["GITHUB_OUTPUT"], "a") as stream:
        for name, value in values.items():
            stream.write(f"{name}={value}\n")


def reference():
    repository = os.environ["GITHUB_REPOSITORY"].lower()
    if not re.fullmatch(r"[a-z0-9_.-]+/[a-z0-9_.-]+", repository):
        raise ValueError("invalid GITHUB_REPOSITORY")
    return f"{registry.HOST}/{repository}/devcontainer"


def resolve(tag, *, readonly):
    result = subprocess.run(
        ["docker", "buildx", "imagetools", "inspect", tag, "--format", "{{.Manifest.Digest}}"],
        cwd=ROOT,
        capture_output=True,
        text=True,
        timeout=120,
    )
    if result.returncode:
        detail = result.stderr.lower()
        # A missing host or credential helper is not a missing image. Preserve
        # those failures instead of hiding them behind an expensive rebuild.
        missing = (
            "manifest unknown" in detail
            or re.search(r"\b404\s+not found\b", detail) is not None
            or re.search(re.escape(tag.lower()) + r": not found\s*$", detail) is not None
        )
        inaccessible = readonly and ("unauthorized" in detail or "denied" in detail or "403" in detail)
        if not (missing or inaccessible):
            raise RuntimeError(f"image lookup failed: {result.stderr}")
        print("No accessible matching image. Preparing it once for this run.", flush=True)
        return None
    digest = result.stdout.strip()
    if not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
        raise ValueError(f"invalid image digest: {digest!r}")
    return tag.split(":")[0] + "@" + digest


def resolve_or_build(publish):
    if publish and (
        os.environ.get("GITHUB_EVENT_NAME") == "pull_request"
        or os.environ.get("GITHUB_REF") not in ("refs/heads/main", "refs/heads/dev")
    ):
        raise ValueError("only trusted main/dev runs may publish images")
    tag = reference() + ":inputs-" + fingerprint()
    image = resolve(tag, readonly=not publish)
    if image:
        print(f"Reusing {image}", flush=True)
        return image
    run("bash", ".devcontainer/bin/configure.sh", timeout=QUICK)
    run(
        "devcontainer",
        "build",
        "--workspace-folder",
        ".",
        "--frozen-lockfile",
        "--image-name",
        tag,
        "--cache-from",
        reference() + ":ci",
        timeout=BUILD,
    )
    if publish:
        # The keyed tag commits successful preparation. Publish the shared
        # cache alias first so a failed alias push cannot be hidden by a warm
        # retry. Cold builds use that alias as their layer cache.
        run("docker", "tag", tag, reference() + ":ci", timeout=QUICK)
        push(reference() + ":ci")
        push(tag)
        image = resolve(tag, readonly=False)
        if image is None:
            raise RuntimeError("published image is unavailable")
        return image
    image = run("docker", "image", "inspect", tag, "--format", "{{.Id}}", capture=True, timeout=QUICK).strip()
    if not re.fullmatch(r"sha256:[0-9a-f]{64}", image):
        raise ValueError("invalid local image ID")
    return image


def prepare(publish, *, start_here=False):
    image = resolve_or_build(publish)
    archive = not start_here and image.startswith("sha256:")
    if start_here:
        start(image, load_archive=False)
    elif archive:
        run("docker", "save", "-o", str(Path(os.environ["RUNNER_TEMP"]) / "devcontainer.tar"), image, timeout=TRANSFER)
    output(image=image, archive="true" if archive else "false")


def consumer_config(config, compose, image, compose_path):
    config = dict(config)
    config.pop("features", None)  # Already installed in the prepared image.
    # The prebuild stores this hook in image metadata. Repeating it in the
    # consumer config makes the CLI execute both copies.
    config.pop("postCreateCommand", None)
    config.pop("configFilePath", None)
    config["dockerComposeFile"] = str(compose_path)
    for service in compose["services"].values():
        service.pop("build", None)
    service = compose["services"][config["service"]]
    service["image"] = image
    # Keep Compose's declared environment intact. The checkout verifier rejects
    # per-command overrides, so mount each runner-cached store at its declared
    # path: the package downloads, Zig's compile objects, and Cargo's
    # intermediate build state.
    work = service["environment"]["ZIG_LOCAL_CACHE_DIR"].rsplit("/", 1)[0]
    for name, target in ci_stores(work, service["environment"]).items():
        service.setdefault("volumes", []).append({"type": "bind", "source": str(CI_CACHE / name), "target": target})
    return config, compose


# Runner-side stores the checks workflow restores between runs.
CI_CACHE = Path.home() / ".cache/glowcap/ci"


def ci_stores(work, environment):
    return {
        "zig-pkg": environment["ZIG_LOCAL_PKG_DIR"],
        "zig-local": environment["ZIG_LOCAL_CACHE_DIR"],
        "cargo-build": work + "/cargo",
    }


def start(image, *, load_archive=True):
    reference = re.fullmatch(
        rf"(?P<registry>{re.escape(registry.HOST)}/[a-z0-9_.-]+/[a-z0-9_.-]+/devcontainer@)?sha256:[0-9a-f]{{64}}",
        image,
    )
    if reference is None:
        raise ValueError("consumer requires an immutable image reference")
    if reference["registry"]:
        pull(image)
    else:
        if load_archive:
            archive = Path(os.environ["RUNNER_TEMP"]) / "devcontainer.tar"
            run("docker", "load", "-i", str(archive), timeout=TRANSFER)
            archive.unlink()
        run("docker", "image", "inspect", image, timeout=QUICK)
        # Dockerfile FROM needs a name, even for the CLI's small UID adjustment.
        # Bind that local name to the verified image ID before creating it.
        local_name = "glowcap-ci:" + image.removeprefix("sha256:")
        run("docker", "tag", image, local_name, timeout=QUICK)
        image = local_name
    run("bash", ".devcontainer/hooks/initialize.sh", timeout=QUICK)
    config = json.loads(
        run("devcontainer", "read-configuration", "--workspace-folder", ".", capture=True, timeout=QUICK)
    )["configuration"]
    compose = json.loads(
        run(
            "docker",
            "compose",
            "-f",
            ".devcontainer/docker-compose.yml",
            "config",
            "--format",
            "json",
            capture=True,
            timeout=QUICK,
        )
    )
    for name in ("zig-pkg", "zig-local", "cargo-build"):
        (CI_CACHE / name).mkdir(parents=True, exist_ok=True)
    directory = ROOT / ".devcontainer/.ci"
    directory.mkdir(exist_ok=True)
    config, compose = consumer_config(config, compose, image, directory / "compose.json")
    (directory / "compose.json").write_text(json.dumps(compose))
    (directory / "devcontainer.json").write_text(json.dumps(config))
    run(
        "devcontainer",
        "up",
        "--workspace-folder",
        ".",
        "--config",
        ".devcontainer/.ci/devcontainer.json",
        timeout=TRANSFER,
    )
    run(
        "devcontainer",
        "exec",
        "--workspace-folder",
        ".",
        "--config",
        ".devcontainer/.ci/devcontainer.json",
        "bash",
        "-c",
        "git config --local user.name 'github-actions[bot]'; "
        "git config --local user.email '41898282+github-actions[bot]@users.noreply.github.com'",
        timeout=QUICK,
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("login")
    commands.add_parser("reclaim").add_argument("--need-gb", type=int, default=60)
    preparation = commands.add_parser("prepare")
    preparation.add_argument("--publish", choices=("true", "false"), required=True)
    preparation.add_argument("--start", choices=("true", "false"), required=True)
    commands.add_parser("start").add_argument("image")
    args = parser.parse_args()
    if args.command == "login":
        login()
    elif args.command == "reclaim":
        reclaim(args.need_gb)
    elif args.command == "prepare":
        prepare(args.publish == "true", start_here=args.start == "true")
    else:
        start(args.image)


if __name__ == "__main__":
    main()
