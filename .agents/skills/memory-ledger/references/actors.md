# Actor layer memory costs

Derivations live at each declaration, and this inventory names delivery, reply,
state box, and actor root costs.

## The ledger

- **Materialized views**: `farDeliverViews`. Views to a far actor that session
  validation counted a reference in are materialized once into the vat's
  allocator and freed when the wire has taken them, because the session
  rewrites a reference in place.
- **Lent views**: `Delivery.lendMessage`. Views to a local actor keep their
  byte leaves where they lie. Their spines, and a reference or a handoff
  whole, are built in an arena: `enqueueLocalDelivery` makes one over the
  vat's allocator per send, and `Turn.sendDelivery` uses the turn's.
  `cloneForQueue` then makes the one copy of the byte leaves, into the queue
  chunk's arena.
- **Opaque ingress custody**: `OpaqueMessage` charges its requested bytes before
  guarded copy admission.
  - `local_delivery.Input.copy` copies the verb and arguments into the queue
    arena. The immutable arguments record every capability the queue retains.
    `completion.retainValues` uses the same tree for callback observations.
  - The queued target and every capability occurrence outlive observer
    cancellation. Callback observations acquire independent retains, and
    projection refusal releases them before callback entry.
  - Consuming retirement prevents repeated cleanup across dispatch, rollback,
    ingress cancellation and teardown.
  - Footprint tests pin the queue row size and turns per chunk
    (`test/actors/vat_footprint_budget_test.zig`).
- **Archive-neutral actor callbacks**: `HandlerFailure` carries immutable
  archive-owned text and scalar error-domain metadata on the call stack.
  - The producing archive catches the error. Receivers recover a typed ordinal
    only in that compilation. Nothing allocates, copies or traverses.
  - `OpaqueMessage.VTable` adds one constant protocol identity, independent of
    its address. `Vat.turn_failure` retains an optional break, its text slice
    and cause, for rollback. A `breakWith` text lives in the turn arena, which
    `Vat.drop_depth` keeps from resetting while the failed turn drops. Turns
    a drop listener runs add their scratch to it until the first outermost
    turn after the drop, which trims back to `steady_turn_arena_bytes`. Sessions and queue rows gain none.
  - The Host footprint test pins the added bytes.
- **Owning local completion**: `local_delivery.Producer` and `VowRow` sizes
  are pinned in `test/driver/core_host/local_delivery_test.zig`. The reply
  destination tag adds one inline word, and the delivering session
  (`Producer.via`, an optional peer handle a trusted forwarder sets so
  `HostTurn.deliveringSession` can name it) adds two.
  - Warm admission allocates those two owners. `Host.Call` separately allocates
    its operation (size pinned in the same test) and exactly the configured reply
    backing.
  - `LocalReply.own` copies directly into the reply buffer before
    state replacement or resolver consumption. Plain data needs no retains.
    For a Host Value, `completion.retainValues` uses the copy as its rollback
    receipt if a later capability has retired.
  - `ReplyAllocator` is a synchronous stack proxy over the fixed backing. Its
    refusal latch distinguishes reply capacity from Host heap pressure without
    another allocation, copy, walk or persistent field.
  - Local forwarding reuses that Producer, row and reply backing. Each hop owns a
    copied input and the existing forwarding context.
  - Measurements cover caller demand, warm admission, terminal live bytes and
    heterogeneous logical copy demand.
- **Public local reply**: `local_completion.Reply` embeds the Producer in one
  allocation (size pinned in `test/driver/core_host/local_effects_test.zig`), plus
  the existing public vow row.
  - One arena materializes trusted output and moves into the reserved Host
    action. Preparation/publication and queue adoption preserve the same
    pointers.
  - A child queued inside a running parent also needs the existing overlapping
    queue chunk and its backing: measured warm send/tell admission costs
    four/three allocations. Tell uses only its discard Producer and queued input,
    with no Call, Host vow row or reply allocation.
  - Constructor refusal, deferred preparation retry and aggregate retirement pin
    custody.
- **Foreign owning answer transfer**: `foreign_forward.ForeignForward` embeds
  the existing `ForwardContext`, actual peer and original Producer custody in one
  box whose size `foreign_forward.zig` asserts. The observed wire vow owns that
  box and answer-release reservation. `prepareWire` projects once into the
  original fixed reply buffer. Canceled observers discard wire occurrences. No
  child Call or resolver pair is created. Tests pin caller allocation count and
  terminal custody.

  `foreign_forward.WireForward` keeps the original wire answer and both peer
  handles in one destination-vow-owned box. Completion lifts the reply and
  prepares its source-session projection in a temporary arena; the answer
  store takes ownership before those projections commit. Either session's
  cancellation releases the box and its pending operations.
- **Ingress clone**: `Vat.send` / `Vat.tell`'s local arm, over
  `model.cloneArgumentSlice`. The far arm's contract inside one vat: a queued
  turn runs at a later `drive` whose first outermost turn resets the very arena
  the handler built its args in. `model.measureArgumentSliceOwnedBytes` walks the
  same shape first, so admission refuses a limit **before any queue mutation**.
- **Far notifications**: `AnswerCell.application_notification_consumed` guards
  one-shot observation within the `AnswerCell` row that
  `test/session/answers_slot_test.zig` pins. `Port.far_listeners` uses dense
  indexed storage: its larger header supports O(1) bulk removal while other
  listeners remain cancellable. Bulk failure frees the store without allocating.
  A Port cutoff refuses old vows, with no completed-answer map.
- **Settle clones**: `Vat.settle_arena`, filled by `settleLocal` and
  `fireFulfilledFar`, whose docs hold the two hazards the clone defends and why
  it can be re-homed but never deleted. A local settle and `settleFar` clone
  the whole value. A wire resolve (`serveResolve`) builds its tree there with
  the byte leaves lent from the event's frame (`model.view.Leaves`).
  Depth-guarded, so it covers a nested drive and a far listener re-entering
  `serve` through a driver pump.
- **Far send verb splice**: `farDeliverTo`. Stack buffer to seven args, then one
  immediately-freed gpa spine, **never the turn arena, because the path is
  callable at depth 0**, where a bump pins until the next outermost turn.
- **Turn failure callbacks**: `reserveBreak` in `actors/vat/turn_commit.zig`.
  Answered far sends reserve shared Vat storage before publication so rollback
  can defer listeners until all participants have undone their effects.
- **Reply sever on install**: `callWithOrigin`. Clones the reply onto the turn arena
  when a `become` will install at this frame's unwind, because the install frees
  the box the reply may borrow. **The gate is the install, not this frame's own
  staging.** An ordinary near-call still returns its reply borrowed, and `serve`
  needs no clone at all, because it copies onto the wire inside the turn window.
- **Moved replies**: `Turn.moveOut` / `moveOutString`, `Vat.moved_replies`. A
  handler that owns its reply's bytes _transfers_ them instead of paying the
  sever, and `callWithOrigin` skips the sever only on pointer identity with that
  turn's own moves, so a reply borrowing any other state is still severed.
- **State boxes**: `StateBox`, `releaseBox`, `ensureUnshared` (ADR-0015). One
  refcounted heap block per actor, so `Vat.snapshot` shares boxes at zero bytes
  copied and a non-snapshotting actor pays one pointer indirection. Deleting the
  layer forces an eager O(total-mutable-bytes) snapshot copy.
- **Retired boxes**: `Vat.retired_boxes`. A `become` install swaps the cell's
  box but its reference falls at the next outermost turn, because an _earlier_
  frame of the same actor may already have returned a reply borrowing it, leaving
  no live frame to copy it.
  - Registration escrows one pointer slot per live actor so last-root release
    and teardown never allocate.
  - `stageBecome` additionally reserves one slot per open frame, not per stage.
  - Burst backing is replaced transactionally at the next outer-turn boundary,
    while the live-actor escrow remains.
- **Forwarding callback identity**: `Vat.forward_listener` retains one function
  pointer per Vat, shared by every owned forwarding context. The C archives
  publish and classify through that exact identity, so teardown and iterative
  settlement do not depend on process-wide identity of compiled private
  functions. The Host footprint check pins the eight-byte charge.
  Listeners and sessions gain no fields or allocations.
- **Turn-forward context**: `reserveForward` owns one `ForwardContext` per
  answered eventual forward. Tells allocate none. Local chains settle iteratively.
  Settlement or `freeOwnedForwardContexts` frees it. `forwardTurnVow` also owns a
  `ForwardRegistration` (size asserted at its declaration) until commit or abort,
  so an existing vow loses only the failed turn's listener. Other forwarding
  contexts gain no fields.
- **Dynamic turn break**: `Turn.breakWith` copies a queued call's diagnostic
  into the turn arena before foreign callback storage expires. `settleLocal`
  copies it into its depth-guarded settle arena before listener reentry.
- **Actor roots**: one `u32` per row (ADR-0014). Each relationship holds one
  root, transferred at the seam that owns it. Root zero retires the row past any
  running frame and parks the box on the retirement capacity registration
  escrowed before the actor became visible.
- **Persistent map nodes**: `collections.PersistentMap` (ADR-0015). O(log n)
  fresh nodes per write with refcounted structural sharing. An immutable trie is
  acyclic, so the count frees with no collector, and retains happen only after
  every allocation in a rebuild succeeds. Rebuilding whole makes `become`
  O(size).
