#!/usr/bin/env bash
# The bounded ocapnviz suite, as a member of `runtime-check`.
#
# `apps/ocapnviz/` is outside the root Deno scope, so no other step runs its
# tests.
#
# Build, type, lint, and format checks live in ocapnviz-build-check.sh because
# they are cache-populating tool work, not a deterministic test deadline.
# That phase checks test modules with --no-run; this phase only executes them.
#
# Test files run in parallel. Run one after another, each file's isolate
# startup cost more than its tests, and the suite outgrew the per-step
# deadline. A test that reads back persisted state installs its own memory
# storage (src/state/memory-storage.ts), since Deno's localStorage is one
# SQLite file shared by every worker.
#
# Deno is part of the declared in-tree toolchain. A missing runtime is a failed
# precondition, not a green test with less coverage.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
app="$root/apps/ocapnviz"

if [ ! -d "$app" ]; then
	echo "ocapnviz-test: $app is missing" >&2
	exit 1
fi

cd "$app"
exec deno test -A --no-check --parallel
