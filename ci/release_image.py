#!/usr/bin/env python3
"""Build, exercise, and publish the versioned Rooms image.

Callers: release-host.yml and release.yml, from the checkout root, one verb per step.

  context              image job: extracts this platform's Linux product
                       archive from the artifact the job has checked into
                       image-context/. Reads VERSION and ARCHIVE_ARCH.
  build                image job: builds the exact single-platform image from
                       image-context/ with the commit time as
                       SOURCE_DATE_EPOCH, saves it under image-artifact/, and
                       appends `image=<sha256>`, the saved file's digest,
                       to GITHUB_OUTPUT. Reads VERSION, IMAGE, IMAGE_ARCH,
                       GITHUB_REPOSITORY, and GITHUB_SHA.
  exercise             image job: loads the saved image and runs
                       tools/check/glowcap_release_image.py against it. Reads
                       VERSION, IMAGE, and IMAGE_ARCH.
  scan ARTIFACTS       scan job: checks the scanned platform's image artifact
                       against the digest its build job reported and loads
                       it for the scanner. Reads VERSION and
                       IMAGE_SHA256_AMD64.
  report-sbom          scan job: appends `sbom=<sha256>`, the digest of the
                       bill of materials under image-sbom/, to
                       GITHUB_OUTPUT. Reads VERSION.
  sbom ARTIFACTS       release job: checks the stored bill of materials
                       against the digest the scan job reported and copies
                       it into release-assets/. Reads VERSION and
                       SBOM_SHA256.
  publish ARTIFACTS    release job, after the run's artifacts are downloaded.
                       Reads GH_TOKEN, GITHUB_ACTOR, IMAGE, VERSION,
                       GITHUB_REPOSITORY, GITHUB_SHA, and each platform's
                       IMAGE_SHA256_<ARCH>, and appends to GITHUB_OUTPUT
                       `digest=sha256:...`, the index the provenance is
                       attested to, and `scanned=sha256:...`, the platform
                       image the bill of materials describes.

Publication checks each platform's image artifact against the digest its
build job reported, loads it, and pushes it as IMAGE:vVERSION-ARCH, then creates the
index IMAGE:vVERSION over the two pushed digests. A re-run finds the tags it
pushed before and requires the same images, so a conflicting tag fails and
nothing is replaced. A refused sign-in, registry read, platform push, or index
push, and a pushed tag the registry does not serve yet, are tried again
(ci/registry.py). IMAGE must be on that registry. Every refusal exits 1
with a `release-image:` message. ci/release_image_test.py drives each verb
against a stub docker.
"""

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

import registry

PLATFORMS = ("amd64", "arm64")
# The platform whose image the bill of materials describes.
SCANNED = "amd64"
ABSENT = ("manifest unknown", ": not found")


def fail(message):
    print(f"release-image: {message}", file=sys.stderr)
    sys.exit(1)


def docker(*arguments, stdin=None):
    return subprocess.run(["docker", *arguments], input=stdin, capture_output=True, check=True, timeout=600).stdout


def shown(*command, timeout, **options):
    """Run a command whose output belongs in the job log."""
    subprocess.run(command, check=True, timeout=timeout, **options)


def remote(reference):
    """The raw manifest the registry serves for a reference, or None when it has
    none. Any other answer is a refusal a later attempt may change."""
    lookup = subprocess.run(
        ["docker", "buildx", "imagetools", "inspect", "--raw", reference], capture_output=True, timeout=120
    )
    if lookup.returncode == 0:
        return lookup.stdout
    error = lookup.stderr.decode(errors="replace")
    if not any(marker in error for marker in ABSENT):
        raise registry.Refused(f"{reference}: {error.strip()}")
    return None


def digest_of(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def verified_archive(artifacts, version, arch, expected):
    """The stored image whose bytes are the ones its build job reported.

    Any job of the run can replace a stored artifact. The digest arrives as
    the build job's output, which no other job can write.
    """
    name = f"glowcap-rooms-v{version}-{arch}.docker.tar"
    found = sorted((artifacts / f"rooms-image-{arch}").rglob(name))
    if not found:
        fail(f"missing Rooms image artifact for {arch}")
    archive = found[0]
    if digest_of(archive) != expected:
        fail(f"{archive} is not the image its build job saved")
    return archive


def served(reference, push):
    """The manifest the registry serves for reference, calling push first when it
    serves none. Every attempt reads the registry before it pushes, so a refused
    push that landed is not pushed again."""
    manifest = remote(reference)
    if manifest is None:
        push()
        manifest = remote(reference)
        if manifest is None:
            raise registry.Refused(f"{reference} is missing after its push")
    return manifest


def publish(artifacts, env):
    image, version = env["IMAGE"], env["VERSION"]
    if not image.startswith(f"{registry.HOST}/"):
        fail(f"IMAGE {image} is not on {registry.HOST}, where publication signs in")
    # Every platform is checked before the first sign-in or push.
    archives = {
        arch: verified_archive(artifacts, version, arch, env[f"IMAGE_SHA256_{arch.upper()}"]) for arch in PLATFORMS
    }
    registry.retried(
        "Registry sign-in",
        lambda: docker(
            "login",
            registry.HOST,
            "--username",
            env["GITHUB_ACTOR"],
            "--password-stdin",
            stdin=env["GH_TOKEN"].encode(),
        ),
    )
    sources = []
    media_types = []
    for arch in PLATFORMS:
        tag = f"{image}:v{version}-{arch}"
        docker("image", "load", "--input", str(archives[arch]))
        expected = docker("image", "inspect", "--format", "{{.Id}}", tag).decode().strip()
        manifest = registry.retried("Push", lambda: served(tag, lambda: docker("image", "push", tag)))
        if json.loads(manifest)["config"]["digest"] != expected:
            fail(f"{tag} is published from a different image")
        sources.append(f"{image}@sha256:{hashlib.sha256(manifest).hexdigest()}")
        media_types.append(json.loads(manifest)["mediaType"])
    annotations = {
        "title": "glowcap Rooms",
        "description": "The glowcap Rooms chat directory and web app",
        "source": f"https://github.com/{env['GITHUB_REPOSITORY']}",
        "revision": env["GITHUB_SHA"],
        "version": f"v{version}",
        "licenses": "Apache-2.0",
    }
    # Buildx combines Docker manifests into a Docker manifest list, which
    # cannot carry OCI index annotations. The images retain their labels.
    flags = []
    if not all(media_type.startswith("application/vnd.docker.") for media_type in media_types):
        flags = [f"--annotation=index:org.opencontainers.image.{key}={value}" for key, value in annotations.items()]
    reference = f"{image}:v{version}"
    index = registry.retried(
        "Index push",
        lambda: served(
            reference, lambda: docker("buildx", "imagetools", "create", "--tag", reference, *flags, *sources)
        ),
    )
    manifests = [entry for entry in json.loads(index)["manifests"] if entry["platform"]["architecture"] != "unknown"]
    if sorted(entry["digest"] for entry in manifests) != sorted(source.split("@")[1] for source in sources):
        fail(f"{image}:v{version} is already published over different images")
    platforms = sorted(f"{entry['platform']['os']}/{entry['platform']['architecture']}" for entry in manifests)
    if platforms != [f"linux/{arch}" for arch in PLATFORMS]:
        fail(f"{image}:v{version} serves {platforms}")
    with open(env["GITHUB_OUTPUT"], "a") as output:
        output.write(f"digest=sha256:{hashlib.sha256(index).hexdigest()}\n")
        output.write(f"scanned={sources[PLATFORMS.index(SCANNED)].split('@')[1]}\n")


def sbom_name(version):
    return f"glowcap-rooms-v{version}.spdx.json"


def scan(artifacts, env):
    """Load the image the scanner reads, held to what its build job reported."""
    archive = verified_archive(artifacts, env["VERSION"], SCANNED, env[f"IMAGE_SHA256_{SCANNED.upper()}"])
    shown("docker", "image", "load", "--input", str(archive), timeout=300)


def report_sbom(env):
    """The digest of the bill of materials this job stores, as this step's output.

    The scanner is outside code, so its file is data the release job attests
    as the scan's result. The digest keeps another job from replacing it.
    """
    written = Path("image-sbom") / sbom_name(env["VERSION"])
    if not written.is_file():
        fail(f"the scanner wrote no {written}")
    with open(env["GITHUB_OUTPUT"], "a") as output:
        output.write(f"sbom={digest_of(written)}\n")


def sbom(artifacts, env):
    """The stored bill of materials whose bytes the scan job reported, as a release asset."""
    name = sbom_name(env["VERSION"])
    stored = artifacts / "rooms-image-sbom" / name
    if not stored.is_file():
        fail("missing the image's bill of materials")
    if digest_of(stored) != env["SBOM_SHA256"]:
        fail(f"{stored} is not the bill of materials its scan job stored")
    shutil.copyfile(stored, Path("release-assets") / name)


def context(env):
    """This platform's Linux product, extracted as the image's build context.

    The step before this one held the whole artifact to what its host reported.
    """
    archive = Path("archive-artifact/glowcap-release") / f"glowcap-v{env['VERSION']}-{env['ARCHIVE_ARCH']}-linux.tar.gz"
    if not archive.is_file():
        fail(f"missing Linux product archive for {env['ARCHIVE_ARCH']}")
    Path("image-context").mkdir()
    shown(
        "tar",
        "--extract",
        "--gzip",
        "--file",
        str(archive),
        "--directory",
        "image-context",
        "--no-same-owner",
        timeout=300,
    )


def build(env):
    """The exact single-platform image, saved for the release job with its digest as this step's output."""
    version, arch, tag = env["VERSION"], env["IMAGE_ARCH"], f"{env['IMAGE']}:v{env['VERSION']}-{env['IMAGE_ARCH']}"
    Path("image-artifact").mkdir()
    epoch = subprocess.run(
        ["git", "show", "-s", "--format=%ct", env["GITHUB_SHA"]], capture_output=True, check=True, text=True, timeout=30
    ).stdout.strip()
    shown(
        "docker",
        "buildx",
        "build",
        "--platform",
        f"linux/{arch}",
        "--build-arg",
        "SOURCE_DATE_EPOCH",
        "--file",
        "image-context/share/glowcap/deployment/rooms.Dockerfile",
        "--label",
        f"org.opencontainers.image.source=https://github.com/{env['GITHUB_REPOSITORY']}",
        "--label",
        f"org.opencontainers.image.revision={env['GITHUB_SHA']}",
        "--label",
        f"org.opencontainers.image.version=v{version}",
        "--tag",
        tag,
        "--load",
        "image-context",
        env=dict(os.environ, SOURCE_DATE_EPOCH=epoch),
        timeout=1500,
    )
    # The runner's Docker driver loads images directly. Save that image
    # instead of requiring a separate builder's file-export support.
    shown(
        "docker",
        "image",
        "save",
        "--output",
        f"image-artifact/glowcap-rooms-v{version}-{arch}.docker.tar",
        tag,
        timeout=300,
    )
    saved = digest_of(Path(f"image-artifact/glowcap-rooms-v{version}-{arch}.docker.tar"))
    with open(env["GITHUB_OUTPUT"], "a") as output:
        output.write(f"image={saved}\n")


def exercise(env):
    """Load the saved image and run the product's image check against it."""
    version, arch = env["VERSION"], env["IMAGE_ARCH"]
    shown(
        "docker", "image", "load", "--input", f"image-artifact/glowcap-rooms-v{version}-{arch}.docker.tar", timeout=300
    )
    shown(
        sys.executable, "tools/check/glowcap_release_image.py", f"{env['IMAGE']}:v{version}-{arch}", arch, timeout=600
    )


ENVIRONMENT = {
    "context": ("VERSION", "ARCHIVE_ARCH"),
    "build": ("VERSION", "IMAGE", "IMAGE_ARCH", "GITHUB_REPOSITORY", "GITHUB_SHA", "GITHUB_OUTPUT"),
    "exercise": ("VERSION", "IMAGE", "IMAGE_ARCH"),
    "scan": ("VERSION", f"IMAGE_SHA256_{SCANNED.upper()}"),
    "report-sbom": ("VERSION", "GITHUB_OUTPUT"),
    "sbom": ("VERSION", "SBOM_SHA256"),
    "publish": (
        "GH_TOKEN",
        "GITHUB_ACTOR",
        "IMAGE",
        "VERSION",
        "GITHUB_REPOSITORY",
        "GITHUB_SHA",
        "GITHUB_OUTPUT",
        *(f"IMAGE_SHA256_{arch.upper()}" for arch in PLATFORMS),
    ),
}
STEPS = {"context": context, "build": build, "exercise": exercise, "report-sbom": report_sbom}
# The verbs that read the run's downloaded artifacts.
READERS = ("scan", "sbom", "publish")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    verbs = parser.add_subparsers(dest="verb", required=True)
    for verb in ENVIRONMENT:
        parsed = verbs.add_parser(verb)
        if verb in READERS:
            parsed.add_argument("artifacts", type=Path)
    args = parser.parse_args(argv)
    env = {name: os.environ.get(name, "") for name in ENVIRONMENT[args.verb]}
    missing = [name for name, value in env.items() if not value]
    if missing:
        fail(f"missing environment: {', '.join(missing)}")
    try:
        if args.verb in READERS:
            {"scan": scan, "sbom": sbom, "publish": publish}[args.verb](args.artifacts, env)
        else:
            STEPS[args.verb](env)
    except registry.Refused as error:
        fail(str(error))
    except subprocess.CalledProcessError as error:
        said = error.stderr.decode(errors="replace").strip() if isinstance(error.stderr, bytes) else ""
        fail(f"{' '.join(map(str, error.cmd))} exited {error.returncode}: {said}")
    except subprocess.TimeoutExpired as error:
        fail(f"{' '.join(map(str, error.cmd))} did not finish within {error.timeout} s")
    except OSError as error:
        fail(str(error))
    return 0


if __name__ == "__main__":
    sys.exit(main())
