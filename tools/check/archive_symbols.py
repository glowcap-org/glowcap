"""Link native macOS libraries and verify the installed C ABI.

The generated header supplies the export list. Shared libraries must expose
exactly that API. Static archives also carry private compiler support.
"""

import re
import subprocess
import sys
from pathlib import Path


def declarations(header):
    text = re.sub(r"/\*.*?\*/|//[^\n]*", "", header, flags=re.S)
    names = set(re.findall(r"^\w[\w\s*]*\b(glowcap_\w+)\s*\([^;{}]*\);", text, re.M))
    if not names:
        raise ValueError("generated header contains no ABI declarations")
    return names


def link_macos(header, output, arguments):
    # Root each entry point in the static archive and hide everything else.
    symbols = []
    for name in sorted(declarations(header.read_text())):
        symbols.extend([f"-Wl,-u,_{name}", f"-Wl,-exported_symbol,_{name}"])
    subprocess.run(
        ["xcrun", "clang", "-dynamiclib", "-Wl,-dead_strip", *symbols, *arguments, "-o", output],
        check=True,
        timeout=120,
    )


def exports(library):
    with library.open("rb") as source:
        magic = source.read(8)
    if magic[:4] == b"\xcf\xfa\xed\xfe":
        result = subprocess.run(["nm", "-gUj", str(library)], capture_output=True, text=True, check=True, timeout=10)
        return {name.removeprefix("_") for name in result.stdout.splitlines() if name}
    flags = ["--defined-only", "--extern-only"]
    if magic[:4] == b"\x7fELF":
        flags.append("--dynamic")
    elif magic != b"!<arch>\n":
        raise ValueError("expected a shared library or static archive")
    result = subprocess.run(["nm", *flags, str(library)], capture_output=True, text=True, check=True, timeout=10)
    names = set()
    for line in result.stdout.splitlines():
        words = line.split()
        if len(words) >= 2:
            name = words[-1].split("@", 1)[0]
            if magic != b"!<arch>\n" or name.startswith("glowcap_"):
                names.add(name)
    return names


def main():
    if len(sys.argv) >= 5 and sys.argv[1] == "link-macos":
        link_macos(Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4:])
        return
    if len(sys.argv) != 3:
        sys.exit("usage: archive_symbols.py LIBRARY HEADER")
    library, header = map(Path, sys.argv[1:])
    try:
        expected = declarations(header.read_text())
        actual = exports(library)
        missing, unexpected = expected - actual, actual - expected
        if missing or unexpected:
            raise ValueError(
                f"missing: {', '.join(sorted(missing)) or 'none'}; unexpected: {', '.join(sorted(unexpected)) or 'none'}"
            )
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f"archive-symbols: {library}: {error}")


if __name__ == "__main__":
    main()
