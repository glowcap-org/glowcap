---
type: static
description: How bindings find the C archives, how the archives are packaged, and which registry identities the packages use.
sources:
  - resource: /bindings/
  - resource: /bindings/c-abi-resolve.json
  - resource: /tools/c-abi/
---

# Finding and packaging the C archives

The [Swift package](swift/README.md) links static libraries from the same
checkout. Run `zig build swift-archives -p zig-out/swift` for the target
you link. SwiftPM uses the local headers and the library search path you
supply. It does not download release archives. The `Onion` trait adds a
static archive via `swift-onion-archives`. The `Iroh` trait requires the
shared library from `iroh-abi` at link time and at runtime.

A published package downloads the C archives of its own version from the
GitHub release on first use. In a checkout, run `zig build`, and the bindings
find the resulting libraries under `zig-out/lib` instead.
[Releasing a version](../docs/maintaining.md#releasing-a-version) owns the
publication procedure.

For published packages the machine-readable contract is
[`c-abi-resolve.json`](c-abi-resolve.json), as decided in
[ADR-0023](../docs/decisions/adr/ADR-0023-binding-archive-resolution.md).

## Package ownership

Glowcap LLC maintains the project at
[glowcap-org/glowcap](https://github.com/glowcap-org/glowcap), with documentation
at [glowcap.org](https://glowcap.org). Every package uses Apache-2.0 and the
`abi_version` in `build.zig`, with alpha stability. Registry ownership is
established separately from GitHub organization membership.

| Registry | Identity | Published by |
| --- | --- | --- |
| crates.io | `glowcap` | `publish.yml`, as the crates.io trusted publisher. |
| PyPI | `glowcap` | `publish.yml`, as the PyPI trusted publisher. The Python import is also `glowcap`. |
| JSR | `@glowcap/*`, one package per workspace member | `publish.yml`, through the packages linked to this repository. |
| Racket catalog | `glowcap`, installing the `glowcap` collection | `publish.yml`, pointing the catalog entry at the release's binding ZIP with the catalog account its `racket` environment holds. |
| GHCR | `glowcap-org/glowcap-rooms` and `glowcap-org/glowcap/devcontainer` | `release.yml` publishes and attests the Rooms image. `devcontainer-image.yml` publishes the development image. |
| npm | `@glowcap/*` | Not published. JSR's npm compatibility serves npm users and grants no npm scope. |

The [registry publishers](../docs/maintaining.md#registry-publishers) section
holds the one-time registry setup each row needs.

## Finding the archives

Bindings that resolve published archives use this order:

1. `GLOWCAP_LIB_DIR`, when set
2. the versioned download cache
3. `zig-out/lib` when running from a checkout
4. the operating system's library search on Linux.

A set `GLOWCAP_LIB_DIR` is the only place searched. An archive missing from
it is an error, and no later step is tried.

Windows and macOS never reach the fourth step, because their loaders also
search the working directory for a library named without a path, and a file
placed there would load. Packaging targets Linux and macOS, so Windows needs
`GLOWCAP_LIB_DIR` or an in-tree build until its runtime and release path
exist.

Rust resolves its libraries at build time. TypeScript, Python, and
Racket resolve shared libraries when they load. iroh is a separate
library in both cases.

Rust's optional `iroh` and `webrtc` features link shared libraries. An
application using them must ship those libraries and configure its runtime
loader, through its own executable's rpath or the platform library path.
For local runs, set `LD_LIBRARY_PATH` on Linux or `DYLD_LIBRARY_PATH` on macOS
to the SDK's `lib` directory. `GLOWCAP_LIB_DIR` selects build-time libraries
but does not configure the operating system's loader for an application.

## Rehearsing language packages

```sh
zig build bindings-package-check
```

This builds a Python source distribution and its wheel, packages the Rust
crate and Racket collection, and exercises installed consumers outside the
checkout. It also builds Rust API docs without C libraries and checks
all nine TypeScript packages with `deno publish --dry-run`. Nothing is uploaded.
The bindings CI phase runs this rehearsal before qualification.
Each package carries the repository's Apache license text. The rehearsal
compares the packaged copy with its source.

Generator-only omission policies live under `bindings/ffi_omissions/`, outside
the published package roots. The rehearsal refuses a package path with a part
ending in `.zig` or `.zon`, or a part named `zig` or `zig.exe`, ignoring case.
It checks the Python source distribution and wheel, the Rust crate, the Racket
collection, and every tracked file under `bindings/ts` before the JSR dry run.
The release workflow applies the same check to the files it packs into the
Racket release ZIP.

The C-library checks use the locally built SDK. The same script with
`--registry <version>` installs a published version from each registry in a
fresh consumer with no local SDK, and `publish.yml` runs it after each upload.
Rust documentation on docs.rs uses all features and skips C-library
resolution, following [docs.rs's build contract](https://docs.rs/about/builds).

JSR is the TypeScript publication path. Its npm compatibility is separate
from publishing packages directly to npm. The browser Wasm artifact remains
an explicit application build input, as the [browser guide](ts/web/README.md)
describes. Racket installs as the `glowcap` collection, with imports such as
`(require glowcap/glowcap glowcap/glowcap-tcp)`.

### Download behavior

A binding decides whether to download from where it runs. Outside a checkout,
a cold cache downloads the binding's version unless `GLOWCAP_SKIP_DOWNLOAD=1`
is set. Inside a checkout, the binding uses `zig-out/lib` and downloads only
when `GLOWCAP_DOWNLOAD=1` is set, so a tree ahead of its release attempts no
network.

A binding is inside a checkout only at its own path in one, such as
`bindings/python/glowcap`, under a root that holds `build.zig` beside
`include/glowcap_ocapn.h`. The contract names those two files, and its
`package_copies` give each binding's path. A binding accepts its own path alone
and searches no other directory above itself, so a directory that holds an
installed package cannot supply its libraries.

Downloads require HTTPS through redirects and a matching entry in `SHA256SUMS`.
Extraction accepts regular files under `lib/` only. Links and path traversal are refused.
`GLOWCAP_STRICT=1` turns a network or tool failure into a hard error instead of
continuing to the local fallbacks.

`GLOWCAP_RELEASE_BASE_URL` points at a different release host.
`GLOWCAP_ALLOW_INSECURE=1` permits HTTP for a controlled test mirror. Normal
loads reject it.

Set `GLOWCAP_CACHE_DIR` to a directory controlled by the build or runtime
account. By default, bindings look under an absolute `XDG_CACHE_HOME`, then
under `.cache` in the home directory from `HOME` or `USERPROFILE`. If none of
these supplies a location, they skip the cache and continue library resolution.
The ABI version and normalized target select the directory underneath it.

Target names match `zig build c-sdk-pack`, such as `x86_64-linux` and
`aarch64-macos`. The normalization rules live in
[`../tools/c-abi/c-abi-host-aliases.json`](../tools/c-abi/c-abi-host-aliases.json).
Rust begins with `CARGO_CFG_TARGET_ARCH` and `CARGO_CFG_TARGET_OS`. The other
bindings normalize common aliases such as `amd64`, `arm64`, and `darwin`.

## Recovering an interrupted download

Use a local cache with working file locks. The bindings and the shell installer
share one writer per version and target. A second installer waits up to 30
seconds, then follows the configured failure policy. A warm cache needs no
lock. The shell installer uses `flock` or Perl to take the same lock.

If the writer dies, retry the install. Once the operating system releases the
lock, the next writer checks for a finished library before downloading again.
It verifies the checksum and extracts into a separate directory before moving
`lib` into place. An interrupted download never serves as a cache hit.

Leave `.install.lock` in place. Its presence says nothing about who holds the
lock. Deleting it while someone is installing can allow two writers at once.

## Building release archives

```sh
zig build -Doptimize=safe c-sdk-pack -Dcpu=baseline
```

This writes checksummed archives for the current target under
`zig-out/release/`.

**Replacing the output.** The tarball and checksums replace the contents of
that directory as one unit, so keep downloads somewhere else. If the build
fails in a way it handles, it restores the previous contents. If restoring
fails too, the error names the staging directory it kept. Power loss is not
handled.

**Build requirements.**

- `c-sdk-pack` refuses Debug mode, so a bare invocation cannot publish
  development binaries. Other Release modes are available for an embedding
  that documents a size or speed choice.
- It requires baseline CPU instructions and a build that matches the running
  host's OS, architecture, and ABI, so a package named by its architecture
  does not depend on CPU features of the machine that built it.

**What goes in.** The archive table in `build.zig` is the release manifest.
Packaging copies only those libraries and their public headers, by name, so
leftover files in `zig-out` cannot add a target or an internal artifact. Each
tarball also carries the repository's `PROVENANCE.md` and its license files. The
tarballs contain regular files and no library symlinks.

**What it checks.** Before returning, the step extracts the tarball outside
the checkout. It then builds and runs:

- one C program for every self-contained static archive
- one C program across the packaged shared libraries, which also loads the
  iroh companion through them

It also compares the extracted `PROVENANCE.md` byte for byte with the one in
the source tree.

The [glowcap product package](../apps/rooms/host.md) is a separate download
for CLI and Rooms users. It includes private runtimes, prepared browser assets,
and individual/team skills without C development archives or headers.
The same release matrix builds and verifies both products.

The optional relay archive is self-contained: its pinned, namespaced Mbed TLS
client is linked privately into `libglowcap_net_transport_relay`, so a binding
discovers and distributes no second runtime library. Packages that omit the
relay archive carry no TLS artifact or dependency.

The release workflow uses the same archive set. A manual run rehearses the
four host builds and the two Linux container images from their exact product
archives without attesting or publishing anything, and keeps the archives of a
failed proof as run artifacts.
[Releasing a version](../docs/maintaining.md#releasing-a-version) describes
the tag push that publishes the archives.
