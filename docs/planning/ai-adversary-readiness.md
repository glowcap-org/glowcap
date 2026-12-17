# AI adversary readiness

Status: active plan, waiting for maintainer review before work starts. Delete
it when the last step lands and the threat model, the security policy, and the
test guide own the result.

## What this is for

An attacker with an AI model reads all of glowcap's source, reasons about
where a check is missing, and tries thousands of ideas in the time a person
tries one. It can also write a message that talks another AI agent into
misusing access that agent holds.

Out-searching that attacker is a contest of money, and glowcap would lose it.
A proof is not a contest. A rule proved for every input holds against any
number of attempts, and checking the proof costs seconds in CI.

So this plan turns each security promise into a law, a statement about every
possible input, order, or history that a proof checker verifies. The result
is a security case: one table that takes each promise to the law that proves
it, the test that ties the law to the code, and the assumptions left over.
That table is also what a reviewer reads, so a review starts from the
argument instead of from the whole source.

The other AI risk is AI-found weaknesses in the mathematics of encryption
itself. The threat model's section on
[an opponent who breaks elliptic curves](../threat-model.md#an-opponent-who-breaks-elliptic-curves)
says what glowcap keeps if that happens, and the
[algorithm watch](../upstream-watch.md#algorithms) says what would replace
each algorithm.

## Where things stand

- **AI already finds real flaws in mature code.** In 2026 Anthropic reported
  that its models found vulnerabilities in OpenSSL and wolfSSL, two widely
  used and long-reviewed cryptography libraries. Both were mistakes in the
  code, not in the mathematics.
- **The promises are written down.** The security policy lists the rules
  that must never break. The threat model names every input glowcap reads
  from someone it does not trust, with its reader, its size limit, what
  searches it, and the test that proves a refusal.
- **Many laws already exist.** The test tree holds dozens of proved law
  books, each beside the tests of the code it describes. They cover session
  tables, descriptors, handoffs, delivery order, framing, and a Rooms bot's
  workspace, among others.
- **The two are connected.** The threat model's
  [rule table](../threat-model.md#what-proves-each-rule) takes each security
  rule to the laws that bear on it, the tests that tie them to the code, and
  what no law states. Its last column is the work left. One rule, that a
  reference names the same row under either codec, has no law at all.
- **A proof covers a model, not the code.** Each law book is tied to the Zig
  code by tests that run both. Parsing bytes, allocating memory, and
  cryptography stay with bounded limits, generated-input search, and
  published vectors, because a model cannot stand in for them.
- **Some inputs have no search.** The threat model says so itself: fetching
  an object by its secret name, results coming back from the Rust libraries
  behind iroh and WebRTC, and one over-long reply from a Tor proxy.
- **A Rooms bot's limit is capability.** A `safe` bot may use only the bot's
  own commands and the rights its access link carries. No law states what a
  bot holding only that access can reach, whatever it is told.

## The decision

**Prove the rules. Do not buy searches.**

- **A law per promise.** Each rule in the security policy and each limit in
  the threat model gets a law quantified over every input or history, not a
  list of examples.
- **The security case is one table.** It lives in the threat model. Each row
  names the promise, the law, the test that ties the law to the code, and
  what the row still assumes. An empty cell is a visible gap.
- **An assumption is a missing variable.** A law that holds only if a peer,
  a schedule, or a size behaves is rewritten to hold for every behavior.
  A limit is a constant with a range, proved for the whole range.
  What cannot become a variable is short and listed once under the rule
  table: the compiler, the cryptographic primitives, the proof checker, and
  the tests that tie each model to the code.
- **A law comes from the promise, not the code.** Its statement is taken
  from the security policy or the specification. A law rewritten to match
  what the code does would prove the defect.
- **Bounds, not vigilance, protect the byte readers.** Where no model fits,
  the protection is a fixed limit checked before the work, with a test at
  the limit and one past it.
- **Capability, not instructions, limits a bot.** A bot cannot be made
  immune to persuasion. What protects a room is that the bot holds only the
  narrow access its job needs, so the law is about reach, not obedience.
- **No recurring AI spend.** Nothing in the release procedure starts an AI
  model. An AI read of the finished security case is a one-time review of
  its assumptions, at whatever size the maintainer chooses.

Other ways it could go:

- **AI agents that search for flaws before each release.** It costs model
  time on every release, finds only what that run happens to reach, and an
  opponent with more money still reaches further.
- **More generated-input search only.** It never finds a logic flaw that
  needs understanding the protocol.
- **A single audit.** It finds what is wrong today and nothing after the
  next change. A law keeps holding, and CI refuses the change that breaks it.

## Steps

1. **Prove what no law states.** The rule table's last column names five
   statements. Each becomes a law this way:
   - Write it as a law over every sequence of frames, beside the tests of
     the code that owns it, and tie it to that code.
   - Break the law on purpose in a scratch copy to show the checker refuses
     it.
   - Plant the defect it forbids in a scratch copy of the code to show a
     test fails, so the law cannot pass while the code is wrong.
   - Move the statement from the last column to the laws column.

   Test: the last column is empty for the first four rules.
2. **Check the table mechanically.** Add a source check that every rule in
   the security policy has a row, and that a row with no law says so. Test:
   a rule added to the policy with no row fails the check.
3. **Bound the inputs no model fits.** Add generated-input search for
   fetching by secret name, for results from the Rust libraries, and for the
   over-long Tor proxy reply. Give every untrusted input a test at its limit
   and one past it. Test: no input in the threat model has an empty search
   or refusal cell.
4. **State what a `safe` bot can reach.** Write the law that a bot holding
   only its issued access reaches nothing beyond it, for any message or file
   it receives. Tie it to the bot's permission code. Test: the bot guide's
   description of `safe` matches the law, and a change that widens the bot's
   reach fails the proof.
5. **Hold the trusted base.** For each dependency glowcap calls, say on the
   dependency page how it is pinned and held. Test: every primitive and
   library the rule table's list names has that line.
6. **Hand it to review.** Update the security policy to say which rules are
   proved, which are bounded, and what is assumed. Remove the roadmap item
   and delete this file.

## Parallel work

| Lane | Steps | Owns | Starts |
| --- | --- | --- | --- |
| 1. Security case | 2, then 5 and 6 | the rule table's check, the security policy | now |
| 2. Laws | 1 | the new law books, their tests, and their table rows | now |
| 3. Bounds | 3 | the search tests and their threat-model cells | now |
| 4. Bots | 4 | the Rooms bot law and its tests | now |

Lane 1 alone edits the roadmap and this plan.

## A flaw found along the way

Writing a law sometimes shows the code breaks it. While glowcap is
prerelease, that flaw is fixed in the open like any other defect, with the
test that shows it and a changelog line. The security policy still governs a
report from outside.

## Settled with the maintainer

- **Laws, not AI spend.** Protection comes from proofs and bounds that hold
  whatever an opponent spends. No step depends on running AI searches.
- **Fixes are public while glowcap is prerelease.** Nothing found by this
  work is held back.
- **Outside review is the maintainer's business.** This plan produces a
  security case worth reviewing. Whether, when, and by whom it is reviewed
  is not part of the plan.

## Who runs what

- **Steps 5 and 6** are doc work with a mechanical check. A small model can
  do each once its lines are listed.
- **Steps 2 and 3** are check and test code behind existing steps. A mid
  model fits.
- **Steps 1 and 4** state what must be true for every input. Choosing the
  law is design, so the planner writes each law's statement, and a mid model
  writes the proof and the tie to the code.

[Rules for every batch](#rules-for-every-batch) holds what every handed-out
batch follows.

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
- **Close.** After the batch's commit, delete that batch's lines from this
  plan, run `zig build source-check`, and commit that edit.

## Where the code is

- `docs/threat-model.md`: the untrusted inputs, each with "Read by",
  "Bounded by", "Searched by", and "Refusal proved by". The unsearched ones
  are "A sturdyref fetch, by swissnum", "A result from the Rust library
  behind iroh or WebRTC", and the SOCKS5 over-long case under "Tor control
  and SOCKS replies".
- `SECURITY.md`: the table of rules under
  [What counts as a security issue](../../SECURITY.md#what-counts-as-a-security-issue),
  and the disclosure terms.
- `test/*/fuzz_test.zig` and `test/net/fuzz/`: the existing searches.
- `test/README.md`: the list of law books. The `bend-laws` skill under
  `.agents/skills/` is the procedure for writing one.
- `ci/bend_books.py`: where a new law book is registered.
- The bot guide: [What the bot may do](../rooms/bot.md#what-the-bot-may-do)
  and [Choosing the agent and its permission](../rooms/bot.md#choosing-the-agent-and-its-permission).
  `apps/rooms/`: the bot code.
- `docs/dependencies.md` and `PROVENANCE.md`: what glowcap is built from,
  and the rule that nothing generated is sent to another project.
