"""Internal: resolve where the glowcap shared libraries live.

Publishable cascade (ADR-0023, see ``c-abi-resolve.json`` and
``bindings/README.md``):

1. ``GLOWCAP_LIB_DIR`` (configure) wins: never downloads.
2. Abi-versioned download cache under ``GLOWCAP_CACHE_DIR`` (default
   ``$XDG_CACHE_HOME/glowcap/c-abi`` or ``~/.cache/glowcap/c-abi``).
3. In-tree ``zig-out/lib`` when a glowcap checkout is discoverable (dev only).
4. Bare library name (OS dynamic-linker search): refused on Windows and
   macOS, whose loaders also search the working directory for one.
   Elsewhere a last resort, retained as a resolution note.

Download posture (native C-ABI packaging practice): HTTPS-only base URL,
required SHA256SUMS verification before extract, extract only the ``lib/``
prefix with path-traversal rejection, size-capped transfer. A package outside
a checkout downloads its own version unless ``GLOWCAP_SKIP_DOWNLOAD=1``. A
checkout uses ``zig-out`` and downloads only with ``GLOWCAP_DOWNLOAD=1``, so a
version with no release attempts no network inside the tree. Hygiene failures
(non-HTTPS, checksum miss/mismatch, unsafe/link tar members, extract
refusal) always hard-fail. ``GLOWCAP_STRICT=1`` fail-closes soft paths
(network/tooling). ``GLOWCAP_ALLOW_INSECURE=1`` is the only escape from HTTPS.

The resolver prints only the notice that it is downloading. A soft failure or
the bare-name fallback becomes a resolution note: an archive that then fails
to load carries the notes on its ``OSError``, and once the package has loaded,
``take_runtime_failures()`` returns them as ``library-resolution`` events.
"""

from __future__ import annotations

import hashlib
import json
import os
import pathlib
import platform
import re
import shutil
import sys
import tarfile
import threading
import time
import urllib.error
import urllib.request
from collections.abc import Callable
from typing import NoReturn


def _lib_file(stem: str) -> str:
    """Platform-specific shared-library filename for an archive stem."""
    return (
        f"lib{stem}.dylib"
        if sys.platform == "darwin"
        else f"{stem}.dll"
        if sys.platform == "win32"
        else f"lib{stem}.so"
    )


def _env_truthy(name: str) -> bool:
    # Fixed set: 1 / true / yes (case-insensitive, trimmed).
    return os.environ.get(name, "").strip().lower() in ("1", "true", "yes")


def _package_dir() -> pathlib.Path:
    return pathlib.Path(__file__).resolve().parent


_CONTRACT: dict | None = None


def _contract() -> dict:
    global _CONTRACT
    if _CONTRACT is None:
        path = _package_dir() / "c-abi-resolve.json"
        with path.open(encoding="utf-8") as f:
            loaded = json.load(f)
        if loaded.get("require_https") is not True:
            raise RuntimeError("c-abi-resolve.json: require_https must be true")
        if loaded.get("require_checksum") is not True:
            raise RuntimeError("c-abi-resolve.json: require_checksum must be true")
        _CONTRACT = loaded
    return _CONTRACT


def _want_release_fetch(dev_root: pathlib.Path | None) -> bool:
    """Cold-cache network gate: a package outside a checkout downloads its
    version unless GLOWCAP_SKIP_DOWNLOAD; a checkout only with GLOWCAP_DOWNLOAD."""
    if dev_root is None:
        return not _env_truthy("GLOWCAP_SKIP_DOWNLOAD")
    return _env_truthy("GLOWCAP_DOWNLOAD")


def _find_dev_root(package_dir: pathlib.Path | None = None) -> pathlib.Path | None:
    """The checkout this package runs from. Only this binding's own position in
    a checkout counts, the directory that holds its copy of the contract. A
    search through every directory above would let whoever can write to one of
    them, such as a shared temporary directory holding an installed package,
    supply the libraries this process loads."""
    here = _package_dir() if package_dir is None else package_dir
    contract = _contract()
    position = pathlib.PurePosixPath(contract["package_copies"]["python"]).parent.parts
    if here.parts[-len(position) :] != position:
        return None
    root = here.parents[len(position) - 1]
    if (root / contract["checkout_marker"]).is_file() and (root / contract["version_header"]).is_file():
        return root
    return None


def _abi_version(dev_root: pathlib.Path | None, contract: dict) -> str:
    if dev_root is not None:
        header = dev_root / str(contract["version_header"])
        try:
            text = header.read_text(encoding="utf-8")
        except OSError:
            return str(contract["abi_version"])

        def macro(name: str, default: int) -> int:
            m = re.search(rf"^#define\s+{re.escape(name)}\s+(\d+)\s*$", text, re.M)
            return int(m.group(1)) if m else default

        return (
            f"{macro('GLOWCAP_VERSION_MAJOR', 0)}."
            f"{macro('GLOWCAP_VERSION_MINOR', 1)}."
            f"{macro('GLOWCAP_VERSION_PATCH', 0)}"
        )
    return str(contract["abi_version"])


def _apply_contract_template(tmpl: str, *, version: str, target: str, cache_base: str = "") -> str:
    return tmpl.replace("{version}", version).replace("{target}", target).replace("{cache_base}", cache_base)


# All host aliases from tools/c-abi/c-abi-host-aliases.json (source_check per-port presence).
_HOST_ALIAS_CORPUS = (
    "x86_64",
    "amd64",
    "x64",
    "aarch64",
    "arm64",
    "macos",
    "darwin",
    "macosx",
    "Darwin",
    "linux",
    "Linux",
    "windows",
    "win32",
)


def _host_target_triple() -> str:
    """Host → zig build c-sdk-pack target (`tools/c-abi/c-abi-host-aliases.json`)."""
    machine = platform.machine().lower()
    arch = {"x86_64": "x86_64", "amd64": "x86_64", "x64": "x86_64", "aarch64": "aarch64", "arm64": "aarch64"}.get(
        machine, machine
    )
    # system is .lower()'d so Darwin/Linux appear via lower; macosx/win32 mapped.
    system = platform.system().lower()
    zig_os = {"darwin": "macos", "macosx": "macos", "linux": "linux", "windows": "windows", "win32": "windows"}.get(
        system, system
    )
    return f"{arch}-{zig_os}"


def _cache_lib_dir(contract: dict, version: str, target: str) -> pathlib.Path | None:
    override = os.environ.get("GLOWCAP_CACHE_DIR")
    if override:
        base = pathlib.Path(override)
    else:
        for name, suffix in (
            ("XDG_CACHE_HOME", "glowcap/c-abi"),
            ("HOME", ".cache/glowcap/c-abi"),
            ("USERPROFILE", ".cache/glowcap/c-abi"),
        ):
            location = pathlib.Path(os.environ.get(name, ""))
            if location.is_absolute():
                base = location / suffix
                break
        else:
            return None
    layout = str(contract["cache_layout"])
    return pathlib.Path(_apply_contract_template(layout, version=version, target=target, cache_base=str(base)))


# Notes wait here until the failure journal installs its sink. The cap
# bounds a resolver retried in a loop before the package ever loads.
_NOTE_CAP = 16
_notes_lock = threading.Lock()
_pending_notes: list[str] = []
_note_sink: Callable[[str], None] | None = None
# Each resolution also keeps its notes beside the path it returns, so a load
# of that path that fails names them whether or not the journal took them.
# Keyed by path, so it holds one entry per archive this process resolves, and
# a later clean resolution of the same path clears it.
_NOTES_PER_PATH = 8
_resolving = threading.local()
_notes_by_path: dict[str, tuple[str, ...]] = {}


def _note(msg: str) -> None:
    collecting = getattr(_resolving, "notes", None)
    if collecting is not None and len(collecting) < _NOTES_PER_PATH:
        collecting.append(msg)
    with _notes_lock:
        sink = _note_sink
        if sink is None:
            if len(_pending_notes) < _NOTE_CAP:
                _pending_notes.append(msg)
            return
    sink(msg)


def _resolution_notes(path: str) -> tuple[str, ...]:
    """The notes the latest resolution of ``path`` made."""
    with _notes_lock:
        return _notes_by_path.get(path, ())


def _install_note_sink(sink: Callable[[str], None]) -> None:
    """Route resolution notes, including those already taken, to ``sink``."""
    global _note_sink
    with _notes_lock:
        backlog = tuple(_pending_notes)
        _pending_notes.clear()
        _note_sink = sink
    for msg in backlog:
        sink(msg)


def _soft_fail(msg: str) -> None:
    if _env_truthy("GLOWCAP_STRICT"):
        raise RuntimeError(msg)
    _note(f"{msg} (soft-fail)")


def _hard_fail(msg: str) -> NoReturn:
    """Hygiene/security failures always fail closed (never gated on STRICT)."""
    raise RuntimeError(msg)


def _require_https(base: str) -> None:
    if base.startswith("https://"):
        return
    if _env_truthy("GLOWCAP_ALLOW_INSECURE"):
        return
    _hard_fail(f"refusing non-HTTPS release base URL: {base}")


class _ReleaseRedirectHandler(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        # An HTTPS release may redirect to its CDN, but never to cleartext.
        # The insecure override permits an explicitly configured HTTP mirror.
        if req.type == "https" and not newurl.startswith("https://"):
            _hard_fail(f"refusing non-HTTPS release redirect: {newurl}")
        _require_https(newurl)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def _download(url: str, dest: pathlib.Path, *, max_bytes: int, stall_seconds: int, user_agent: str) -> None:
    _require_https(url)
    req = urllib.request.Request(url, headers={"User-Agent": user_agent})
    opener = urllib.request.build_opener(_ReleaseRedirectHandler())
    with opener.open(req, timeout=stall_seconds) as resp:
        length = resp.headers.get("Content-Length")
        if length is not None and int(length) > max_bytes:
            raise OSError(f"Content-Length {length} exceeds max_tarball_bytes {max_bytes}")
        written = 0
        with dest.open("wb") as out:
            while True:
                chunk = resp.read(1024 * 1024)
                if not chunk:
                    break
                written += len(chunk)
                if written > max_bytes:
                    raise OSError(f"download exceeded max_tarball_bytes {max_bytes}")
                out.write(chunk)


def _verify_sha256(sums_text: str, tarball: str, tarball_path: pathlib.Path) -> None:
    expect = None
    for line in sums_text.splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[1].lstrip("*") == tarball:
            expect = parts[0].lower()
            break
    if expect is None:
        raise OSError(f"SHA256SUMS has no entry for {tarball}")
    with tarball_path.open("rb") as archive:
        got = hashlib.file_digest(archive, "sha256").hexdigest()
    if got != expect:
        raise OSError(f"SHA256 mismatch for {tarball}: got {got}, want {expect}")


def _safe_extract_lib(tarball_path: pathlib.Path, stage: pathlib.Path, *, prefix: str) -> None:
    """Extract only regular files under prefix/, rejecting traversal and links."""
    stage_resolved = stage.resolve()
    prefix_slash = prefix + "/"
    with tarfile.open(tarball_path, "r:gz") as tf:
        for member in tf.getmembers():
            name = member.name
            if name.startswith("./"):
                name = name[2:]
            if name != prefix and not name.startswith(prefix_slash):
                continue
            parts = pathlib.PurePosixPath(name).parts
            if pathlib.PurePosixPath(name).is_absolute() or ".." in parts:
                raise OSError(f"refusing unsafe tar member: {member.name}")
            if member.issym() or member.islnk():
                raise OSError(f"refusing link tar member: {member.name}")
            # Everything else that is not a regular file or a directory gets
            # the same verdict the other resolve ports reach. Skipping a
            # device or fifo member instead would extract partially where
            # every other port hard-fails.
            if not (member.isfile() or member.isdir()):
                raise OSError(f"refusing non-file tar member: {member.name}")
            dest = (stage / name).resolve()
            if not str(dest).startswith(str(stage_resolved) + os.sep) and dest != stage_resolved:
                raise OSError(f"tar member escapes stage: {member.name}")
            tf.extract(member, path=stage, set_attrs=False)


def _fetch_into_cache(contract: dict, version: str, target: str, cache_lib: pathlib.Path) -> None:
    base = os.environ.get("GLOWCAP_RELEASE_BASE_URL", contract["default_release_base_url"])
    _require_https(base)
    tag = _apply_contract_template(str(contract["release_tag_template"]), version=version, target=target)
    tarball = _apply_contract_template(str(contract["tarball_template"]), version=version, target=target)
    url = f"{base}/{tag}/{tarball}"
    cache_root = cache_lib.parent
    cache_root.mkdir(parents=True, exist_ok=True)

    if os.name != "posix":
        _soft_fail("release cache installation requires a POSIX file lock")
        return
    import fcntl

    # Keep the inode in place. Closing the descriptor releases the lock even on process death.
    with (cache_root / ".install.lock").open("ab") as lock:
        deadline = time.monotonic() + 30
        while True:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    _soft_fail(f"timed out waiting for cache lock at {lock.name}")
                    return
                time.sleep(0.1)

        marker = _lib_file(str(contract["marker_shared_stem"]))
        if (cache_lib / marker).is_file():
            return

        stage = cache_root / ".incoming"
        if stage.exists():
            shutil.rmtree(stage)
        stage.mkdir()
        try:
            _install(contract, cache_lib, stage, tarball, url, f"{base}/{tag}/SHA256SUMS")
        finally:
            shutil.rmtree(stage, ignore_errors=True)


def _install(
    contract: dict, cache_lib: pathlib.Path, stage: pathlib.Path, tarball: str, url: str, sums_url: str
) -> None:
    user_agent = str(contract["user_agent"])
    stall_seconds = int(contract["stall_seconds"])
    tarball_path = stage / tarball
    print(f"glowcap: downloading {url}", file=sys.stderr)
    try:
        _download(
            url,
            tarball_path,
            max_bytes=int(contract["max_tarball_bytes"]),
            stall_seconds=stall_seconds,
            user_agent=user_agent,
        )
    except (urllib.error.URLError, OSError) as err:
        _soft_fail(f"download failed: {url} ({err})")
        return

    sums_path = stage / "SHA256SUMS"
    try:
        _download(
            sums_url,
            sums_path,
            max_bytes=int(contract["max_sums_bytes"]),
            stall_seconds=stall_seconds,
            user_agent=user_agent,
        )
    except (urllib.error.URLError, OSError) as err:
        _hard_fail(f"checksum required before extract: SHA256SUMS download failed ({err})")
    try:
        _verify_sha256(sums_path.read_text(encoding="utf-8"), tarball, tarball_path)
    except OSError as err:
        _hard_fail(str(err))

    prefix = str(contract["extract_prefix"])
    try:
        _safe_extract_lib(tarball_path, stage, prefix=prefix)
    except (tarfile.TarError, OSError) as err:
        _hard_fail(f"tar extract failed: {err}")
    extracted = stage / prefix
    if not (extracted / _lib_file(str(contract["marker_shared_stem"]))).is_file():
        _hard_fail(f"tarball missing shared library in {prefix}/")
    if cache_lib.exists():
        shutil.rmtree(cache_lib)
    extracted.rename(cache_lib)


def _lib_dir() -> pathlib.Path | None:
    """Directory to load archives from, or None for a bare name (OS search)."""
    override = os.environ.get("GLOWCAP_LIB_DIR")
    if override:
        return pathlib.Path(override)

    contract = _contract()
    dev_root = _find_dev_root()
    version = _abi_version(dev_root, contract)
    target = _host_target_triple()
    cache_lib = _cache_lib_dir(contract, version, target)
    marker = _lib_file(str(contract["marker_shared_stem"]))
    zig_out = (dev_root / "zig-out" / "lib") if dev_root is not None else None

    if cache_lib is None:
        return zig_out if zig_out is not None and zig_out.is_dir() else None
    if (cache_lib / marker).is_file():
        return cache_lib

    if zig_out is not None and (zig_out / marker).is_file():
        # GLOWCAP_DOWNLOAD refreshes the cache even when zig-out exists.
        if _env_truthy("GLOWCAP_DOWNLOAD"):
            _fetch_into_cache(contract, version, target, cache_lib)
            if (cache_lib / marker).is_file():
                return cache_lib
        return zig_out

    if _want_release_fetch(dev_root):
        _fetch_into_cache(contract, version, target, cache_lib)
        if (cache_lib / marker).is_file():
            return cache_lib

    if zig_out is not None and zig_out.is_dir():
        return zig_out
    return None


def _lib_path(stem: str) -> str:
    """Resolve an archive: absolute path under the cascade, or a bare name.
    The notes this resolution makes stay beside the path it returns."""
    notes: list[str] = []
    outer = getattr(_resolving, "notes", None)
    _resolving.notes = notes
    try:
        path = _resolve_lib_path(stem)
    finally:
        _resolving.notes = outer
    with _notes_lock:
        if notes:
            _notes_by_path[path] = tuple(notes)
        else:
            _notes_by_path.pop(path, None)
    return path


def _resolve_lib_path(stem: str) -> str:
    name = _lib_file(stem)
    directory = _lib_dir()
    if directory is not None:
        return str(directory / name)
    # A bare name rides the OS search path. The Windows and macOS loaders
    # search the working directory for one, so a library planted there would
    # load. The contract refuses it on both, and elsewhere the fallback is noted
    # (a system install or LD_LIBRARY_PATH).
    if _host_target_triple().rpartition("-")[2] in _contract()["bare_name_refused_os"]:
        raise RuntimeError(
            "glowcap: could not resolve an absolute path for "
            f"{name}; set GLOWCAP_LIB_DIR or populate the abi-versioned cache "
            "(a bare library name is refused on this system, where the loader also searches the working directory)"
        )
    _note(f"loading bare {name} via the OS search path")
    return name
