---
id: ADR-0017
status: accepted
date: 2026-10-19
tags: ["net", "resilience", "memory", "performance", "host", "scheduling", "backpressure", "node"]
decision: "A completion connection stops arming reads when pending outbound bytes cross its high-water mark."
supersedes: []
superseded_by: []
amends: []
amended_by: []
---

# ADR-0017 Outbound pressure and fairness

## Context

A slow reader can make one connection retain committed replies indefinitely. A pressured recipient must not stop unrelated sessions from making progress.

## Decision

The connection resumes arming reads on drain and releases capacity beyond its explicit steady retention bound. This applies backpressure before admitting more work that would produce replies.

A Node action refused by one session's outbound pressure parks on the session that refused it, which can be the recipient's or the session a value comes from. It becomes runnable when that session's outbound falls under its waterline, or when that session ends. Ordering is per refusing session rather than one global FIFO across independent peers.

A full session does not block other sessions' Node actions. Another session's pressure keeps a finishing session open only while it holds back a settlement the finishing session's partner is owed. That wait ends when the full session has room or ends, or at the finishing session's own deadline.

## Alternatives and consequences

Dropping a committed reply would violate protocol state. Condemning a merely slow recipient turns normal flow control into a failure. Repeatedly rotating a refused action can spin, and reserving capacity before its actual recipient is known duplicates admission policy.

The queue and parked row remain bounded owners. This does not promise that an application can produce unlimited output or that arbitrary peers make progress. Session resource limits and application admission still apply.

## Evidence

Completion backpressure, stalled-recipient, fairness and bounded-retention scenarios run under `zig build test`. The [benchmark guide](../../../bench/README.md) separates idle and busy costs.
