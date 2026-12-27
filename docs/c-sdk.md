---
type: static
audience: human
description: Extract the C SDK and compile a program against its headers and libraries.
sources:
  - resource: /include/glowcap_ocapn.h
  - resource: /tools/build/release.zig
---

# glowcap C SDK

Use glowcap from C to connect to OCapN peers, call their objects, and host
objects of your own. The SDK contains the headers and libraries used by
glowcap's language bindings.

Download `glowcap-c-vVERSION-ARCH-OS.tar.gz` for the SDK. The separate
`glowcap-vVERSION-ARCH-OS.tar.gz` product contains the command line, Rooms,
browser assets, and agent skills. Both are on the [release page](https://github.com/glowcap-org/glowcap/releases).

Choose the archive for your operating system and processor. `aarch64-macos`
is Apple Silicon, and `x86_64-macos` is Intel. The Linux archives need glibc
2.39 or newer, and the macOS archives need macOS 15 or newer.
Verify the download using the checksum and attestation instructions on its
release page, then extract it into an empty directory named `glowcap-sdk`.

The extracted SDK contains:

| Path | Contents |
| --- | --- |
| `include/` | Public C headers |
| `lib/` | Static archives and shared libraries |
| `share/glowcap/release.json` | Version, target, minimum runtime, and source revision |
| `share/glowcap/DEPENDENCY-NOTICES.txt` | Bundled dependencies' license and attribution texts |
| `PROVENANCE.md`, `LICENSE-*` | Project provenance and license terms |

## Compile a program

You need a C compiler. Set `sdk` to the absolute path of the extracted SDK:

```sh
sdk="$PWD/glowcap-sdk"
cat > version.c <<'C'
#include <stdint.h>
#include <stdio.h>
#include "glowcap_ocapn.h"

int main(void) {
    uint32_t major, minor, patch;
    glowcap_abi_version(&major, &minor, &patch);
    printf("%u.%u.%u\n", major, minor, patch);
    return 0;
}
C
cc -I"$sdk/include" version.c -L"$sdk/lib" \
  -Wl,-rpath,"$sdk/lib" -lglowcap_ocapn -o version
./version
```

The program prints the SDK's ABI version. The rpath tells the operating
system where to find the SDK's shared library. If you move or ship
your application, arrange a library path for that installation.

## Run two peers in memory

Save [host_embedder_pump.c](https://github.com/glowcap-org/glowcap/blob/main/examples/c/host_embedder_pump.c)
beside `version.c`. Choose the revision recorded in
`share/glowcap/release.json` in your SDK when downloading the example.
It connects two hosts by passing bytes between them, so you can follow
a handshake and see how the program handles a refusal without opening
a socket.

```sh
cc -I"$sdk/include" host_embedder_pump.c -L"$sdk/lib" \
  -Wl,-rpath,"$sdk/lib" -lglowcap_host -lglowcap_ocapn -o pump
./pump
```

The last line should read `host_embedder_pump: embedder choreography OK`.
Each library has its own header. The [C ABI guide](https://github.com/glowcap-org/glowcap/blob/main/docs/consuming-from-c.md)
covers ownership and calling conventions for the [other examples](https://github.com/glowcap-org/glowcap/tree/main/examples/c).

## Signals

Creating a transport netlayer or a driver loop installs handlers for SIGIO
and SIGPIPE that do nothing, and they stay installed for the life of the
process. glowcap cancels a blocked connection by sending SIGIO to its own
thread, which interrupts the call only while a handler is installed.

Each new netlayer or loop installs them again, so a handler of your own for
either signal lasts until the next one is created. If you install one for
SIGIO, it must return, and you must not set `SA_RESTART` on it.

The handlers live in the library that installed them. If the loader cannot
keep a shared library mapped, creation fails with `ArchiveNotResident`
before either handler changes. If you link a static archive into a plugin,
keep that plugin loaded for the life of the process.

## Use a language binding

Point `GLOWCAP_LIB_DIR` at this SDK's absolute `lib` directory, then follow
your language's [binding guide](https://github.com/glowcap-org/glowcap/tree/main/bindings).
For Rust, this selects libraries at build time. Shared iroh and WebRTC
libraries must also be on the operating system's runtime library path.

See the [packaging guide](https://github.com/glowcap-org/glowcap/blob/main/bindings/PACKAGING.md)
for download behavior and library resolution.
