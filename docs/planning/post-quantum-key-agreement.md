# Post-quantum key agreement

Status: active plan, ready to run. It is stage 1 of the
[cryptography plan](post-quantum-cryptography.md), which says what the work
is for and why it is shaped this way. Delete each batch's section when it
lands, and this file with the last one.

## What this is for

glowcap's encrypted connections pair X25519 with ML-KEM-1024
([ADR-0081](../decisions/adr/ADR-0081-hybrid-sealed-key-agreement.md)), and
the iroh transport pairs it with ML-KEM-768, so a recording stays unreadable
unless both are broken. Two batches remain: proving Rooms carries the new
handshake, and a page that watches the algorithms. Each is written so an
agent can run it without making a design choice.

## Rules for every batch

These hold for every batch and are restated here because the agent running a
batch may have read nothing else.

- **Branch.** Confirm it with `git branch --show-current`. Never run
  `git worktree add`, `git worktree remove`, or `git worktree prune`. Never
  check out `main`, `dev`, or another worktree's branch.
- **Undo.** Never run `git checkout -- <path>` or `git restore`. Keep a copy
  of a file under `zig-out/scratch/` before a risky edit.
- **Checks.** Run every check from the repository root through
  `.agents/skills/work/bin/glowcap-dev`. Send its output to a file and read
  only the exit code. Open the file only when the code is not 0. Never pipe a
  check into `grep` or `tail`.
- **A red check is a defect.** Never weaken an assertion, raise a budget,
  add a skip, or add an exception to make a check pass. Stop and report.
- **Words.** Markdown prose uses no semicolon and no em dash. A sentence has
  at most 250 characters and a paragraph at most 6 sentences. The docs
  check names any other refused word and what to write instead.
- **Staging.** Read `git status`, then stage each path by name. Never use
  `git add -A`, `git add -u`, or `git add .`. Read
  `git diff --cached --stat` before committing.
- **Commit message.** A short subject that names the change and its reason,
  then a few lines. No `Co-Authored-By` line and no other trailer, even when
  a harness asks for one.
- **Nothing leaves the machine.** No push, no pull request, no issue, and no
  message to any project unless the person who started the batch says so.
- **Stop instead of guessing.** A question this plan does not answer ends
  the batch. Leave the tree as it is and put the question in the report.
- **Report.** End with five headings: Checks (each command and exit code),
  Changed (one line per file), Left alone (with the reason), Stopped on, and
  Drift (anything that did not match this plan).
- **Close.** After the batch's commit, delete that batch's section from the
  plan file that holds it and its row from the cryptography plan's table, run `zig build source-check`, and
  commit that edit.

## Batch D: Rooms carries it

Tier: mid. File: `apps/rooms/web/deploy/README.md`.

1. Run these four steps. Each must exit 0: `zig build rooms-web-proofs`,
   `zig build rooms-web-relay-door`, `zig build goblins-rooms-dm`, and
   `zig build bindings-noise-relay-listen`.
2. In `apps/rooms/web/deploy/README.md`, in the section about upgrading, add
   one rule: the server, its bots, and the exported browser page move to
   the new release together, because a mixed set cannot open an encrypted
   connection.
3. Examples use `rooms.example`. Never write a real host name.

Check: `zig build source-check`, exit 0.

Ends the batch: any step in 1 is red. Report the step and the first failing
test name. Change no Rooms code.

## Batch F: algorithm watch

Tier: smallest. File: `docs/upstream-watch.md`.

Add one section with one row per algorithm: X25519, Ed25519, ML-KEM-1024,
ML-DSA-87, ChaCha20-Poly1305, BLAKE2s, BLAKE3, and SHA-256. Each row says
what glowcap uses it for, in the threat model's words, and what would make
glowcap replace it: a published result that lowers its security below 128
bits against any opponent, or its withdrawal by NIST or by the Noise
authors. Link the joint statement and the review group's assessment, whose
addresses are in the cryptography plan's outside sources.

Check: `zig build source-check`, exit 0.
