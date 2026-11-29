---
name: profiling
description: "Use when a path is slow, a performance claim needs attribution, or a change should pay for itself: profile a bench's marked phases under callgrind, rank self cost, change the top of the list, then measure."
---

# glowcap — Profiling

A wall-clock figure says a path is slow. A profile says where the
instructions go. Attribute before changing, and measure after.

## The step

A bench's `profile-*` step runs it under callgrind, built ReleaseFast for the
baseline CPU with valgrind client requests on, and writes
`zig-out/bench-reports/<bench>-profile.md`. `docs/build-steps-apps.md` lists the
profiled benches, and `bench/README.md` says how to read a report. Pass the
bench's own filters after `--`, as in
`zig build profile-loam -- --tasks-only --engine=sqlite`, so one run
attributes one workload.

- Profile the ReleaseFast shape. Debug ranks safety checks and missed inlining.
- Rank self cost by function, then by file. Inclusive cost and call trees
  follow inlining, so the function at the top is where instructions execute
  and the bench source says who asked for them.
- Ir repeats exactly for one build on any machine. Keep the report from
  before a change and diff the phase totals after it. A lower Ir on the
  marked phase is the attribution; the bench's ReleaseFast wall-clock run is
  still the claim, and `zig build bench-ab -- --base=<rev> <bench> ...` makes
  it against the base revision in alternating pairs
  ([bench/README.md](../../../bench/README.md)).
- Callgrind multiplies the bench's own time by tens, so profile the smallest
  workload that reaches the path, and prefer a bench filter to a longer
  deadline.
- Before a wall-clock measurement, run `ps` for rustc, zig, cargo, and other
  agent sessions on the whole host and read `uptime`. A build on the same cores
  moves every figure, and the build lease covers only this worktree. Wait or
  ask while one runs. Gates and fuzzing are not measurements and may share the
  host.

## Marking a phase

A bench marks what it measures with `bench/support/profile.zig`: `begin()`
before the timed loop, `end("<phase>")` after it. Each phase is one callgrind
part, collected alone, so setup and teardown count nothing. Name the phase
what the bench's report row calls it. A new bench joins the `profile-*` family
through its table row in `tools/build/bench.zig` or its own registration, as
`tools/build/loam.zig` and `tools/build/iroh.zig` do.

## Reading the result

- A hashing, checksum, or decode function at the top of a read path is a
  question about what the path recomputes, not about the function. The
  callers table under a leaf names who asked.
- `memcpy` at the top with hundreds of instructions per call is a large
  value passed or returned by value on a hot path. Borrow it or build it in
  place.
- A linear scan at the top at app scale is a table that needs an index.
- Cost in the driver loop at the top is a pump that spins without work.
- A function that stays at the top after a change was not the cause. Diff
  the Ir totals before concluding anything.

## Crediting a change

- When a variant wins, name what else it changed, such as step size, parameter
  count, passes, or CPU, and run that alone on the same inputs before crediting
  the mechanism.
- A change that replaces a working mechanism puts the new common-path cost
  beside the old path's measured cost, in the environment that runs it, before
  it lands. When that cannot be measured first, guard the old path instead.
- Write cost as units times per-unit overhead plus work. A per-unit cost that
  stays flat as the work grows is a count problem, so cut the number of units
  before tuning scheduling or affinity.
- A new or lowered default bound, such as a session cap, a pool, or a buffer
  floor, has consumers beyond `zig build check`. Grep `bench/` for the option's
  owner type and run the bench that builds it with defaults, such as
  `zig build bench-peer-scaling -- --live`.
- Judge font, image, and late-class layout from the two end states, laid out
  with the resource blocked and then loaded, by diffing document height and
  element boxes. A layout-shift score depends on when the swap lands and varies
  with host load.
- Measure clone size and history weight on a fresh `git clone --no-local` of
  the refs that will be published, never in a working checkout. Stale
  remote-tracking refs and unpublished branches inflate the count.
- Keep instruction counts, percentages, and bench rows in the bench report or
  the handoff, never in a decision record. A run of profile-driven steps that
  converges on one design gets one record for that design.
