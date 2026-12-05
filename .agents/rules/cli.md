---
description: "Execution model: gates, the devcontainer front, generated state, and git posture."
alwaysApply: true
---

# glowcap — Execution Model

## Gates

Run every gate from the repository root through the front, as in
`.agents/skills/work/bin/glowcap-dev zig build check`. The front enters this
worktree's devcontainer, applies the per-test deadline,
and holds one build lease per worktree. When a contender exits 75, inspect the
owner it names before changing code. Set `GLOWCAP_BUILD_LEASE_TIMEOUT` only
when waiting is the work. Exit 74: cache volume under its floor
([notes](../../.devcontainer/README.md#persistent-paths)).

The aggregate gates and what each covers are listed under [Everyday steps and
checks](../../docs/build-steps.md#everyday-steps-and-checks). Choose evidence
by the boundary that changed:

- Read a gate's result from its own exit code, and open its log only when
  that code is red. Redirect output to a file, never a pipe: a pipe reports
  the last command's status, and a green log can echo `failed command:`.
- During implementation, run the narrowest check for the changed boundary.
- `-Dtest-filter=<name>` takes one literal substring and skips analysis: code
  reached only by unmatched tests is never compiled. No matching tests is no
  evidence.
- `-Dtest-layer=<layer>[,<layer>]` compiles only those layers' tests, so a
  changed signature needs every layer that implements it.
- Run bare suites once at plan integration, then combine compatible final gates.
- Take options from the owning phase in `ci/groups.py`; gates with different
  optimization modes need separate invocations.
- Before running, name the changed boundary and the evidence it invalidates.
  After a review, compaction, or red gate, rerun only the affected step.
- Record command, exit status, scope, and environment limits in the handoff.
- A prose-only edit needs `source-check`. An executable example also needs its
  owning check.
- Reproduce a failure with a focused run before another aggregate run (the
  [debugging skill](../skills/debugging/SKILL.md)). Zig error-set mechanics
  live in the [zig-error-sets skill](../skills/zig-error-sets/SKILL.md).
- Bound CapTP and socket work with a deadline of tens of seconds: a silent hang
  is an unbounded wait.

## Devcontainer

The committed `.devcontainer/` is the environment of record.
[The environment notes](../../.devcontainer/README.md) own every procedure.

- [`pins.sh`](../../.devcontainer/pins.sh) and
  [`checksums.sh`](../../.devcontainer/checksums.sh) own tool versions. Move
  them with `.devcontainer/bin/update-pins.sh` and never weaken a check to
  accept an update.
- A toolchain-check failure means the container is older than the image.
  Rebuild it and never hand-install.
- A browser-preparation failure names its own remedy. Rebuild only when the
  pin's libraries are newer than the image's.
- Update the AI harnesses and Playwright's browsers through
  `.devcontainer/bin/tools.sh`, never by hand, and never set
  `PLAYWRIGHT_BROWSERS_PATH`.
- Zig's cache lives in the per-worktree `glowcap-dev-<worktree>-zig-work`
  volume. `zig-out/` stays at the worktree root.

## Generated State

`tools/check/source_check/project_shape/registries.zig` owns the list of
never-committed build output, caches, and exports, held against `.gitignore`
and the index.

Committed FFI tiers and headers are generated, and their first lines name the
`gen-*` step that writes them. A C signature change edits the Zig export, its
`symbols.zig` row, and the header prose in both the doc comment and
`tools/gen/header/*.zig`. Signatures and shared layouts affect native and wasm32
fingerprints.

After a signature or generator input changes, run `zig build gen`: it rewrites
every mirror `check` verifies, in dependency order. In an idle test wait,
check active development commands (`rooms-dev`, `site-rooms-page`) and fix
straightforward breakage.

## Git Posture

[`docs/maintaining.md`](../../docs/maintaining.md) owns the promotion and
publication workflow, including the `tools/release-tag.py` tag front. Local integration into `dev` is distinct from
publication. Only the promote workflow moves `main`, and an agent review is
never human approval. Remote actions still require the maintainer's direction.

Commit, rebase, or integrate within the user's authorized scope. A request to
commit for another agent's handoff includes integration into local `dev`.

- One session owns one linked worktree. Read the branch with
  `git branch --show-current`, never infer it.
- Never run `git worktree add|remove|prune`, check out `main`, `dev`, or
  another worktree's branch, or move `main`.
- `git checkout -- <path>` and `git restore` destroy uncommitted work. Undo a
  probe from a copy saved in the scratchpad.
- Stage explicit paths after reading `git status`, never `-a`/`-u`/`add .`.
  Read `git diff --cached --stat` against the intended change before
  committing: the integrate gate catches a dirty tree, not a mis-staged one. Never amend in a shared worktree.
- Commit messages name the change and its reason. Never add provenance or
  assistance trailers (`Co-Authored-By` and friends):
  [`PROVENANCE.md`](../../PROVENANCE.md) owns the disclosure. Existing
  trailers stay.
- `git cherry-pick A B..C` is one revision walk: A is dropped when it is an
  ancestor of B. Pick A alone first.
- Before replaying commits onto a squash-merged base, compare the local base's
  tree with the merged head's: a difference conflicts in the first commit that
  touches those lines.
- Commit small on the worktree, because `dev` takes one commit per change.
  Start with `.agents/skills/work/bin/glowcap-integrate --sync`. Publish
  without `--sync`: it rebases onto `main` and `dev`, makes one commit from
  the branch's tree (several commits squash under `-m "<subject>"`), signs it
  with the maintainer's key, and compare-and-swaps `dev`. Without a reachable
  signing key it refuses and moves nothing. Branch commits also follow the
  [signing requirements](../../docs/maintaining.md#repository-protection).
  It refuses a decision record id the rebased tree holds twice: renumber
  yours and retry.
