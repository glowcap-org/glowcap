---
id: ADR-0068
status: accepted
date: 2026-10-26
tags: ["pipelining", "desc-answer", "promise", "driver", "host", "c-abi"]
decision: "A received answer reference lifts to a Host capability promise that settles with the answer."
supersedes: []
superseded_by: []
amends: [ADR-0003]
amended_by: [ADR-0070]
---

# ADR-0068 Promise arguments

## Context

CapTP lets a caller pass a promise as an argument. On the wire that is a
`desc:answer` reference naming one of the caller's pending questions, which
the receiver holds as an inbound answer. The session layer already admits
such a reference (`session/validate/passable.zig`) and the engine already
settles every inbound answer through one funnel
(`engine/outbound/drain.zig`), whether the application, a forwarder, a
projection, or a resolution chain settled it. The Host refused the reference
when lifting arguments into application values, so a hosted object could not
receive a promise the caller had not resolved, although the specification
lets a caller name one of its pending questions there. ADR-0003 made a pending
answer a send target for the sender. This record makes a received pending
answer a capability for the receiver.

## Decision

A received `desc:answer` reference lifts to a Host capability promise, the
same kind of row an inline give already creates
(`driver/core/capability_promise.zig`). The row's identity dimension is the
answer's exact incarnation, `AnswerTarget` (name plus row id), so two
occurrences of one pending answer lift to one capability and a reused wire
position never aliases an older question. The answer payload records which Host promise
watches it, and the Host retains the payload so the stored resolution survives
`op:gc-answers`.

The Host learns of settlement through the Node action queue it already drains
for inline-give settlement. When the engine drains a settled answer whose
payload names a Host promise, it publishes one action on a seat the Host
reserved at lift. The Host pump follows the engine's resolution chain walker
to a terminal outcome: a reference lifts through the ordinary capability lift
and fulfills the row, data fulfills the row with an owned value whose nested
capabilities are retained, a break breaks the row, and a chain that lands on
another pending answer moves the subscription there. An answer already
settled at lift time lifts its stored value directly: a reference shortens to
that capability with no promise row, and data or a break settles a fresh row.

A capability promise therefore has a data settlement. A send or tell to a
promise already settled to data is refused as `UncallableTarget` before
anything queues, and a listen fulfills with the data. A send queued while the
promise was pending breaks when it settles to data. A tell queued there has no
caller to hear that, so the Host's failure journal names it (ADR-0031). A
capability from another session is a reference like any other: the partner gets
a handoff give, and this side's promise settles to the capability itself, as it
does for each capability inside settled data.
Settlement, backpressure parking, and queued
operation dispatch stay in the one row state machine.

A call and a forward queue on a pending promise as a send does, and the
caller's answer is the settled target's reply. The vow row owns the session
that answer arrives on and hands it to the waiting call or forward when it
fires. A promise that settles to another pending promise hands its queued
operations to that promise in order, behind what it already holds.
`queue_cap` is an admission bound on the row an operation first queues on. A
hand-on never fails admitted work, so the onward row can sit past the bound
and then admits nothing more until it drains. A send of raw wire arguments is bound to one session and
holds no Host retain, so it refuses a pending promise.

A send between two actors of one Host rides no session, and its vow is a
promise all the same. The Host owns that promise row, so no session's close
ends it. The local reply stages the promise as it publishes, and a public
local row keeps its drained completion until its release, as a session row
does.

An operation queued on a promise is charged to its sender's session. A send,
tell, call, or forward with no session is charged to the Host instead, and
waits on a promise no session owns. The promise's queue holds them with every
other operation there, up to the Host's own `queue_cap`. Each keeps the reply owner a direct send would
have used. When the promise settles it is delivered as that direct send would
have been: onto the actor's queue, or over the settled capability's home
session, whose answer is read into the same reply. Releasing a send's vow or
dropping a call while it still waits withdraws it, as for a session's queued
send.

A full actor queue is the one place the two differ. A direct send returns
that refusal to a caller who can send again. A waiting operation has no
caller, so it keeps its place and the settlement finishes once the actor's
turns make room. A message that an empty queue would refuse can never fit,
and fails with that cause.

An operation queued inside a turn waits for that turn's outcome, whoever
queued it. A failed turn withdraws it and fails its waiter with the turn's
failure, as the [turn sends decision](ADR-0058-transactional-turn-sends.md) does for
the turn's other sends.

Each session is held to a bound on lifted answer promises, a `SessionLimits`
field beside `max_pending_withdraws`, with a typed refusal before any retain
or row exists. An answer already settled to data lifts a row that owns a copy
of it for each mention, so a second `SessionLimits` field bounds the promises
lifted from settled answers and the copies they own, each refused before it is
made. Closing the session that
owns the answer breaks every promise lifted from it through the same path
that breaks its inline gives. Each row is a named cost in the memory ledger.

Outbound, a public Host vow is passable as a capability argument. On every
session, the vow's own included, it lowers through the local promise
projection ADR-0003 already names, which costs one export row and one
settlement message per session it reaches. An answer position belongs to the
peer that asked the question. CapTP has no form for naming the receiver's
question back to it (upstream issue 168), so the open answer is never the
form. The engine holds the same rule: a `desc:answer` in any message names its
sender's question, and a resolution this side sends carries none. A queued
call or reply forwarded back to the partner with one inside breaks its
question, because the reference would name a different question on arrival.
One Host verb and one C verb perform the projection, and each
binding's send and tell accept its promise type where they accept a
capability.

A projection a promise still owes is the second link between an answer and a
Host promise. Its virtual answer on the recipient's session names that
promise as its owner, with no payload retain and no lifted-answer seat, since
the promise's row lists the projection and settles that answer itself. The
link is set when the projection joins a row and cleared when it leaves, by
settlement, rollback, or a move to another promise. The same projection coming
back is found from this link, so it lifts as the promise that owes it in
whatever state that promise is in.

A vow passes in any state until its handle is released. The vow
row keeps the completion the embedder drained, so a vow asked for after it
settled projects as a promise settled to that completion: its data, the
capability it named, or its break. When an embedder drained the completion it
holds the retains, so the row names a capability without retaining it. The
resolution the projection sent holds any partner object it names until the
partner releases the answer (ADR-0070). A drive with no embedder, the Zig Session,
keeps the drained retains on the row until `settle` reads them or the handle
is released. A reply nobody awaited at the time therefore delivers its
capability to `settle`. A promise asked for between the fire and the drain is
staged by the drain. A broken promise projects as a promise too, and breaks
the receiver's with its reason, so a promise passes in every state.

## Alternatives and consequences

Settling the row from the Vat's reply alone would miss forwarded, projected,
and chained settlements, which only the engine funnel sees. A separate engine
event would split settlement notification from the payload that owns its
lifetime. A Host-side map from answer identity to promise would
duplicate a fact the payload can own. Cloning the resolution at lift would
copy what the retained payload already holds.

The row grows one origin arm and one settled-data arm. A listener that
awaits data receives a value rather than a capability, which the Host vow
surface already delivers. Revisit the bound if a workload needs more lifted
promises per session than the withdraw bound allows, and revisit the chain
handling if OCapN adds a wire form for third-party promise shortening.

## Evidence

`test/driver/promise_argument_test.zig` is the acceptance test: a promise
argument reaches the hosted object as a capability that settles with the
answer. Driver tests on `capability_promise` cover data settlement and the
bound. `test/driver/core_host/pending_target_test.zig` covers a call and a
forward waiting on a pending promise, the hand-on, and its bound.
`test/driver/vow_capability_local_test.zig` covers a local send's vow passed
on as a promise, and `test/driver/core_host/host_owned_promise_test.zig`
covers a send, tell, call, and forward with no session waiting on it. The live Goblins interop step holds the wire evidence in both
directions: Goblins awaits a promise glowcap passes, and a glowcap actor reads
a question a hand-built Goblins frame names, because Goblins has no
application form for an answer in argument position.
