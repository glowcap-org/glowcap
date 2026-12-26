---
name: memory-ledger
description: "Use when adding, deleting, moving, or renaming an allocation or copy on the wire path, or a symbol a ledger entry names: the inventory of every named cost and the declaration that owns its derivation."
---

# glowcap — Memory Ledger

The [memory rule](../../rules/memory.md) says when a wire-path allocation or
copy may exist: forbidden by default, named only after a full derivation,
measured when deleted. This file inventories the named costs.

## The ledger

Each entry names a cost and its owning symbol. The declaration's doc comment
holds the hazard, lifetime, and consequence of removal, so read it before
editing the site. `source-check` verifies that every named symbol has a
declaration under `src/`.

### Wire path: session and engine

- **URI rendering**: `uri.writeOwned`. One exact-size allocation shared by peer and
  sturdyref emission, including handoff dial routes. Validation and sizing
  finish before allocation, and the same writer fills it without growth copies.
  The returned URI owns the bytes until its caller releases them.
- **Outbound boundary copy**: `Peer.sendBorrowed` into `model.cloneMessage`
  and `cloneResolution`, for the kinds the queue keeps past admission when a
  driver lends borrowed, fixed-array, or static input: a hello, a release, a
  listen, a resolution, and a deliver whose tree lists a reference, handoff,
  or set, because the session rewrites those slots in place and the Node may
  hold the tree while it stages a handoff. A deliver that lists nothing is
  encoded before the call returns and copies nothing (ADR-0064), and one
  whose values are lent as views leaves the same way through
  `Peer.sendFreight` (ADR-0064). Deleting the clone scatters the same dupes
  into every driver, one per hand-written locator and key copy.
- **Borrowed reply retention**: `outbound.copying.answerTargetView`
  (ADR-0063). A served Host reply with no capability stays a view through
  interception, then copies directly into the answer store. The store serves
  later listeners and pipelined operations after the turn and frame retire.
  The Host builds no temporary model containers for this reply. A C-hosted
  object's reply lends its byte leaves to that same copy (see "C bridge reply
  spine" in `references/host.md` for its containers). A near
  caller receiving explicit views materializes them in `callWithOrigin`
  before actor replacement, which also removes the need for a sever copy.
- **Staged batch custody walks**: `Custody.updateIn`, called by
  `local_custody.update`. A staged batch walks its tree once to hold the local
  references it names and once to return them, outside the inventory below. A
  recipient session with no projected actor and no local promise projection
  skips both walks, and neither allocates.
- **Outbound tree inventory**: `session.inventory.ofMessage` and
  `ofResolution` (ADR-0064). One walk at admission certifies a sent tree's
  depth, struct keys, and retained bytes, and lists the slots that hold a
  reference, handoff, or set, so lowering, shortening, the Node's projection
  passes, reference certification, and export recording loop over the list
  instead of walking the tree again. The list is one allocation per
  inventoried tree that has such a slot, freed when admission ends, and a
  tree with none allocates nothing (`test/session/inventory_test.zig`).
  `PreparedDepositGift` retains that same inventory through commit or
  abandonment, so the infallible commit never allocates a replacement walk.
  Freight, a tree lent as views, takes `Session.certifyFreight` instead
  (ADR-0064): the same rules in one walk that lists nothing, because a
  reference in it is refused, and whose set fold borrows its elements.
- **Owned inbound frame**: `ownedFrameFromView` in `Peer.recvBorrowed`. The
  **only** allocation a steady-state deliver to a live export costs, and the
  irreducible wire-path floor `test/engine/alloc_budget_test.zig` asserts.
  The block carries the message's parse in its head (`Frame.initHeaded`), so
  a message is parsed once at admission and the queued row stays narrow.
  Carrying the parse in the row instead parked it on every warmed session,
  and freeing the row's queue at each drain cost a second allocation per
  turn (`test/engine/footprint_budget_test.zig` and the allocation budget
  hold both ends).
  - The head also lends argument views behind the parse (ADR-0063):
    `head_argument_views` for a frame up to `small_frame_bytes`, then one per `head_view_bytes` of wire up to `head_views_cap`, so a
    deliver's argument tree is parsed once and validation, the Vat, and the
    Host's lift walk views: a handler's `actors.Delivery` reads the frame's
    bytes where they lie (ADR-0063), and a Host handler's `driver.Args` does
    too, as do a C behavior's arguments
    ([Host inventory](references/host.md)), when validation counted no
    reference or handoff slot in the deliver, so the lift runs only for a
    deliver that carries a capability (ADR-0063). `inbound_head_budget_bytes`
    pins the fixed head, the cap pins the views, and the cost is transient,
    freed with the frame. A Syrup list of integers is parsed into words in the
    head's unused room instead (`ValueSlab.beginIntegers`, ADR-0063),
    committed only when every element fits `i64`, so it costs no view
    per element, no turn copy, and no allocation of its own. The same bytes
    hold struct entries (ADR-0063). Typed claims spend their actual byte size,
    and an overflowing Syrup collection releases its cached children before
    falling back to the wire. The head budget and allocation count stay fixed.
  - The block comes from the peer's allocator on every frame: keeping one
    per peer measured no gain (ADR-0063).
- **Boxed parse**: the boxed arm of `events.Parse.decode`. A frame that reaches admission
  without the engine's head (`Peer.feedOwned` from a caller's own storage,
  an external frame, a pipelined rewrite the codec encoded) gets its parse
  boxed once, so the row and the drain stay one shape. The engine's own
  inbound materialization never pays it. A V1.0 resolver callback is the
  one other boxed case (`events.Parse.storeTranslated`): admission keeps the
  deliver as it arrived beside the resolve it means, so `Event.view` hands
  out a borrowed pointer on every path and nothing is translated twice.
- **Recv scratch arena**: `Session.recv_scratch`.
  - The common inbound kinds validate and apply straight from the borrowed
    `model.view.Body` with zero materialization. Handoff is an argument arm on
    the borrowed walk, and `get`/`index`/`untag` stay borrowed.
  - A pipelined deliver queued on its answer builds an owned `Message` on the
    peer's allocator, because the queued call outlives the turn: it is freed
    when it drains or its answer retires, and the pipelined queue cap bounds
    it. The substructure-heavy `gc_*` kinds build theirs as turn scratch that
    dies in the `retain_with_limit` reset every recv entry point runs.
  - Apply dupes anything session-lived onto the gpa, so the reset never
    dangles a table row. Send-side folds stay on the gpa, because no recv turn
    brackets a send.
- **Introduced-import record**: `validate.IntroducedImports`. One walk serves
  validate and apply. Its mention lists and its distinct-fresh table hold
  their first rows in place (`foundation.inline_rows`), so a message with a
  few references allocates nothing, and a longer one spills to the record's
  allocator once. Depth-bounded by `model.max_value_depth`, so a
  nested argument tree fails instead of overflowing the stack.
- **GC fold scratch**: `session/gc.zig` and `answers.prepareGc`. Each
  `op:gc-*` folds its repeated positions in a record that holds eight rows in
  place and spills to the recv arena past that, so an ordinary release
  allocates nothing and an adversarial vector of many distinct ids still
  validates in one pass.
- **Introduced-import event patch**: `Event.introduced_far_imports`
  (`engine/inbound/deliver.zig`). One gpa dupe per reference-introducing deliver, because
  the event outlives the turn record. The dupe is acquired before authority
  applies, so OOM refuses the transaction instead of changing the event's
  bookkeeping shape after commit.
- **Set-uniqueness scratch and compare budget**: `checkBorrowed`, `checkOwned`
  (`session/validate/set_uniqueness.zig`), `SessionLimits.max_compare_visits`.
  - Borrowed sets store one hash/checkpoint row (a `u64` each) per member. Full
    views are cached only for the largest collision run and reused between
    runs. Small rows and collision runs stay on the stack. Spills are freed
    before return, including refusal, so outbound folds need no recv arena.
  - A collided member projects once more, so nested Syrup scans add at most one
    pass over that set's region. Borrowed elements hash and compare as views,
    so no owned tree materializes.
  - Two sets compare as multisets, so a partner can construct an equal-hashed
    pair. Every visit charges the turn's allowance, and exhaustion refuses
    `CompareBudgetExhausted`.
  - On Syrup this re-verifies what decode refused: one named redundant walk,
    kept so the invariant is codec-neutral.
- **Sent-resolve store**: `Session.applySentResolve`. The resolution _moves_
  into the answer row (a consume contract), and the encoder reads it back through
  `peekResolution`, which is what makes a move safe where a borrow would dangle.
  - Before mutation, `ResolutionStorePlan` admits the replacement delta against
    an independent durable byte cap, which GC, promise retirement, and teardown
    release.
  - `GlowcapSessionLimitOptions` and every binding's counterpart expose that cap
    apart from transient outbound pressure.
  - Zero copies and no added Peer footprint, pinned by
    `test/engine/resolve_alloc_budget_test.zig` and
    `test/engine/node/answer_settlement_test.zig`.
- **Inline next subscription**: `deliver_resolver.prepare`. Prepares the
  answer payload and ordinary listener backing before publishing an inbound
  result-producing call. Refusal frees both; commit transfers them to the
  answer store. Deliver-only has neither cost.

  `answers.QueuedCall` retains
  the exact reply name and row stamp in the existing bounded pipeline queue,
  so calls sharing a resolver capability or reusing a released answer position
  cannot alias reply ownership. Its argument-import slice preserves the original
  wire mentions across shortening. It transfers to a local event or forwarding
  GC and frees on refusal. Rewalking rewritten arguments cannot recover that
  ownership. Local replay reverses descriptor perspective in its owned tree
  before encoding the event, without another value-tree allocation or clone.
- **Stored resolution import holds**: `ImportRelease.prepareForValue` and
  `ImportRelease.prepareForIntroduced`. One cold outbox per session, then one
  batch with two exact position/delta arrays per stored resolution naming a
  far import (its hold on those rows) and per capability-bearing forwarded
  result (the same hold, with the retains the reply introduced parked behind
  it, chained to the value's batch). The shared GC model
  requires both arrays. Values naming no far import allocate none of these.
  Final release of the answer payload links the batch into the outbox
  without allocation, and the drain settles the hold before encoding. A
  release naming a held row allocates only when it mixes held and unheld
  entries (`Session.wireRelease`), two arrays the pending queue owns until
  the frame leaves.

  Live and ready batches together spend the inbound-answer count and
  retained-answer byte limits. Bytes stay charged through wire publication.
  Pressure preserves the batch for retry. Emission or teardown frees it. One
  nullable pointer adds eight bytes to a 64-bit safe-mode Peer, four million
  bytes at 500,000 sessions.
- **Settling listener holds**: `ImportRelease.prepareForListener`. One
  allocation per claimed promise row, a batch with its one-entry release, so a
  claim owns at most `max_imports`. A listen that adopts an armed listener
  pays it too, and so does a V1.0 Node listener, whose export's purpose holds
  the pointer (`installNodeSettlingResolver`). It is given back when the last
  consumer leaves or the callback
  is consumed, and frees at once unless a release was held back, which the
  drain then emits. Each hold waiting there carries a retain a partner mention
  granted, so they are bounded by the mentions admitted between two drains,
  and a session at its waterline admits none. The pointer on `ImportedPromise`
  takes the entry from 80 to 88 bytes in a 64-bit safe build, which a comptime
  pin holds.

  The hold adds two words to every import row, `ImportRow.held_back` and
  `ImportRow.stored`, which the footprint pins carry. `stored` also carries
  the sturdyref cache bit, so the row stays four words.
- **Local promise registry**: `local_promise.Registry`. One cold box per
  session with local promise projections, plus two export positions of
  reserved capacity per projection (the projections list and the deferred
  list), freed with the last projection or at teardown. Collection checks
  each projection's own roots there first and scans the answer tables only
  when some projection could be garbage, so a
  pending or wire-held projection never makes every partner release pay a
  partner-sized trace. One nullable pointer adds eight bytes to a 64-bit
  safe-mode Peer, four million bytes at 500,000 sessions.
- **Forwarded reply identity**: `ForwardedReply.prepare`. One entry in the existing
  resolver-purpose map, bounded by the export cap. The fresh local resolver
  binds the original answer's row stamp. It adds no reverse index or payload
  retain. Refusal, callback completion, resolver GC or teardown retires it.
- **Listener fire carriers**: `engine.Outbound.listener_fire`,
  `Session.store_stamp_counter`. POD carriers over the stored resolution or a
  live export's near fulfill. Zero payload copies.
  - Queue-time retains pin the payload's `near` exports across the
    queue-to-encode window against a legal partner `op:gc-exports`, which is
    why fire accounting cannot move to encode time.
  - Row identity stamps make a released-and-reused position leave the fire
    moot instead of shipping another row's payload.
  - Pinned by `test/engine/listener_fire_budget_test.zig`.
- **Outbound byte accounting**: `Peer.queuedOutboundBytes`. One machine word
  per peer, updated where the outbound queue takes or transfers frame ownership,
  so a byte-fed host's backpressure check is O(1) and re-walks no queued
  frame. At 500,000 sessions the fixed charge is about 4 MiB. The peer struct
  and warmed-state checks hold it.
- **Pressure relief latch**: `Peer.latchOutboundRelief`. One flag on the Peer
  and one Node action seat (`NodeServices.reserveRelief`) per session whose
  input was refused while it was saturated, so the relief's `.flush` queues
  without allocating.
  - The seat returns at the relief, at a drain that takes the Peer under its
    budget, or when the Node forgets the Peer.
  - A session under no pressure pays the flag and no seat.
  - Pinned by `test/driver/host_runtime_step/relief_seat_test.zig`.
- **Guaranteed projection settlement**: `Peer.settleAnswerTargetGuaranteed`.
  Lower in place (this path bypasses `send`'s chokepoint), move into the
  answer store, fire from the store.
  - Written exactly once, so a second settlement is refused. No clone on the
    single-store path.
  - A settlement whose carrier allocator or outbound pressure refuses commits
    the store and appends the projection's position to the registry's deferred
    list, whose slot `allocate` reserved. `step` reads the list's end and
    scans nothing.
  - Held by behavior tests, not a budget test.
- **Proxy fan-out**: `proxy_admission.foreignPromiseFulfill`,
  `passable/staging.zig`'s `stage`. One home `op:listen` is shared across recipients,
  never N listens. The Host lifts the fire once.
  - Each recipient owns one bounded materialization because its references,
    gives, and promise positions differ. Object occurrences mint one
    recipient-addressed give each. Promise occurrences share the existing
    home-listener machinery.
  - Admission owns one fixed terminal-break buffer and action seat per
    recipient, so projection, signing, entropy, or teardown failure cannot
    strand it.
  - Bounded by `Node.max_proxy_recipients` and the recipient queue cap.
  - The recipients' staging shares one arena per fire, reset between recipients
    under `steady_proxy_recipient_arena_bytes`, so a full fan-out pays one
    backing allocation, not one per recipient.
- **Inline Passable projection staging**: `Node.stageOutbound`,
  `budget.reserveInline`. One owned message waits for gift ids,
  shared promise listeners and recipient escrows.
  - No partial rewrite, deposit, proxy listener or recipient import is visible.
    Staged bytes and occurrences stay under the recipient's outbound waterline
    and queue cap. Deposits for one exporter are admitted together. Commit moves
    the message without another clone.
  - `Peer.publishAnswerRelease` owns a bounded POD carrier, including before
    staging completes. A release flag keeps `Peer` within its struct budget.
    Success transfers it to Session, and failure drops it. Public release copies
    no position array.
- **Handoff answer callable**: `pipeline_target.Ticket` and
  `AnswerPayload.pipeline_target`. A root answer published as a handoff keeps
  one cold ticket and one reserved `Peer.events` seat for its private local
  callable. Data with handoffs inside adds one slice of gift ids, sorted at
  commit. An answer with no handoff keeps none of these.
  - Final payload release publishes a typed retirement event without
    allocating. The FIFO orders retirement after accepted synthetic
    deliveries. Events carry identifiers, so extracted events retain no Peer
    or Node pointer.

  `ReservableQueue` adds one reservation counter only to the Event queue.
  `Node.pipeline_projection` adds its optional callback and context once per
  Node, with the inline footprint pinned by the Node table test.
  `Event.Answer` shares mutually exclusive deliver and resolve identity storage,
  keeping the private event arm within the existing Event size ceiling.
- **Private forwarding actor**: `pipeline_target.Forwarder`. Host binds one
  ordinary actor and unshared Port export per projected root answer, retaining
  its canonical destination. For handoffs inside data `pipeline_target.Keeper`
  is one such actor per answer, with one slice of canonical retains. Retirement
  removes the binding and releases the retain. A discarded retirement event leaves that responsibility with Port
  teardown. The actor's spawn root transfers to its Port binding.
- **Canonical raw-route pin**: `Session.noteHostCapabilityHold` and
  `ImportTable.Identity`. Copying a raw route into its canonical Host identity
  uses one existing one-import release batch on the home Session. The identity
  memo adds one optional batch pointer beside its three scalar fields, with
  alignment included in `identity_budget_bytes`. It claims no caller wire
  retain. Final canonical release or Session teardown readies the batch once.

  Pins share the existing active-batch and retained-byte caps. Removing the pin
  lets a raw caller's release invalidate an answer that still accepts calls.
- **Projection anchors**: `pipeline.respondToProjection`. One dupe of the field name
  or tag, because the projection outlives the view that carried it. `op:index`
  dupes nothing. Bounded per answer by `max_listeners_per_target` (ADR-0004).
- **Local-delivery frame synthesis**: `pipeline.deliverDrainedCallLocally`. One
  synthesized frame, which the frame-based event model requires: a borrowed frame
  cannot carry a message that never arrived on the wire. Bounded by
  `max_local_deliveries`. Named, not measured.
- **Partner location and key arena**: the `start_session` arm of
  `session/apply.zig`, into `Session.key_arena`. Session tables are authoritative
  and outlive any frame, so the partner's session key and location bytes are
  duped in.
  - When decode supplies verbatim location bytes, **that one buffer is the sole
    owner and the designator is a relocated subslice of it**, not a second
    dupe. Owned-apply has no raw bytes and keeps a designator-only dupe.
  - Every byte-keyed table is O(1), not a `std.mem.eql` scan.
  - **A bump arena is the right owner only because those tables never remove a
    row**, which is why the FIFO-evicting `sturdyref_cache` and the
    individually-removed `pending_enlivens` keep their bytes on the gpa.
- **Sturdyref FIFO topology**: `sturdyref_cache.Entry` retains two inline row
  indexes per admitted cache row. No additional allocation or idle Session
  footprint. Dense removal repairs only relocated rows, bounded by the cache cap.
- **Own-side position slabs**: `session.PositionSlab` under `ExportTable`
  and `OutboundAnswerTable` (ADR-0038). One vector per table over the
  positions this session mints, growing by half plus one slot as `reserve`
  needs and to the exact index on an explicit install. A freed slot is the
  next minted, and no row is hashed. Each slab keeps a free-list head and a
  live count, sixteen bytes on `Peer` for the two. `OutboundAnswerTarget`
  carries the row stamp beside the position, eight bytes more than the
  position in every reader that outlives a turn: the queued resolve event
  (208), the vat's far listener key, and the Host's vow row
  ([Host inventory](references/host.md)). Pinned by
  `test/engine/footprint_budget_test.zig` and
  `test/session/position_slab_test.zig`.
- **Resolver purpose on the export row**: `ExportRow.purpose` (ADR-0038).
  Every export row is 48 bytes, pinned in `export_table.zig`: the count, the
  32-byte purpose union (`.none` on an ordinary export), and the cell's
  binding, with the cell rebuilt from the index. A resolver export adds no
  row to any table, and its answer row holds the export back. The
  purpose leaves with the row, so a retired resolver's tombstone lasts
  exactly as long as the partner's mention. Shortening dedup is one bool on
  the imported promise entry (`shortening_subscribed`), not a reverse row.
- **Shortening GC closure**: `expandGcExportReleases`. Rare outbound-GC
  scratch plus replacement position/delta slices keep edge-owned import retains
  in the same wire operation as the caller's release. They are recorded as the
  two releases they are: the caller's prefix through `recordSend`, the session's
  trailing closure through `recordSessionImportRelease`. Ordinary sends
  allocate nothing here.
- **Session-held import retains**: `ImportRow.session_held`. One word per
  import row. It names which of a row's retains the session releases itself (a
  linked V1.0 resolver's, a pending listener's, a stable shortening edge's), so
  a caller's release is bounded by `ImportTable.releasable` and the fire that
  later addresses the row finds it.
- **Sturdyref enliven dedup**: `Session.notePendingEnliven` (ADR-0007). One
  swissnum dupe per in-flight row, moved into the resolved cache on fulfillment.
  A full resolved cache evicts before insertion. An in-flight row reserves both
  cache structures before committing the fetch, so allocation failure refuses
  the enliven transaction instead of silently disabling dedup.
- **Freed export ranges**: `engine.Node.freed_export_bases`. Export ranges are a
  fixed budget, so a released session's range comes back and is re-handed
  oldest-first. Registration reserves the exact future return slot before the
  range becomes session authority, making release infallible under allocator
  pressure. No layer above keeps a session's base.
- **Canonical set and struct ordering**: `writeCanonicalSet`,
  `writeCanonicalStruct`, `writeHintDict`, `encodeArgumentSetList`,
  `Builder.finishCopying`. Sets encode each element once and sort the encodings,
  freeing the scratch before encode returns. Syrup dictionaries sort borrowed
  keys and iterator checkpoints through `canonical_collection.writeKeyed`, then
  emit each value directly. Its key comparison reproduces the encoded String
  order, including decimal length prefixes. Both codecs keep the first eight
  dictionary entries on the stack and spill larger ordering tables to the
  allocator, freed before return. The allocation budget tests hold a small
  dictionary to its one output allocation.
  - A Cap'n Proto set element snapshots its framed bytes because its builder
    stays live for the graft that follows.
  - An ordinary Cap'n Proto message copies none of its encoded bytes. The
    builder reserves the segment-table word ahead of the segment and
    `Builder.initial_words` ahead of the growth cliff, so `finishOwned` hands its
    one allocation to the frame.
  - A builder still at its reservation hands it over whole through
    `Frame.initOwnedPrefix`, so the frame keeps at most `initial_words` of
    unused words and the encode never depends on an in-place shrink. A builder
    that grew is trimmed, and an allocator that cannot shrink in place copies.
- **Boxed handoff argument**: the handoff arm of `view.zig`'s
  `Argument.toOwned`. Boxed so the largest arm does not set the size of _every_
  `Argument`. `src/ocapn/model/mod.zig` asserts a comptime size ceiling for
  `Argument` and `Resolution`, so un-boxing fails the build.
- **Crypto fixed-width materialization**: `crypto.PeerKey.fromSlice`,
  `crypto.Signature.fromParts`. `std.crypto` takes fixed arrays and offers no
  allocator pattern. The wire has slices.
- **Give-location dialable form**: `handoff_gifter.exporterLocationForRecipient`.
  One decode-and-re-encode per give whose *onion* exporter hello carried
  `glowcap/*` profile hints and whose recipient is not known to be glowcap
  (ADR-0042). Every other give (every non-onion transport, every Goblins
  exporter) takes the null path allocation-free and embeds the verbatim hello
  bytes its receiver's withdrawal keying matches. The derivation lives at the
  declaration.
- **Exporter identity cache**: `exporter_cache.adopt`. A dial that completes
  on its concrete first route, or on a route that proved the exporter's key,
  moves its canonical identity bytes into one row naming the exporter session,
  with no copy. Each session's rows chain from its membership slot through the
  map's own keys: the slot holds the chain head (`Slot.cached_identity`, one
  optional slice per peer) and each row's value adds `Row.next` (one optional
  slice) beside its peer handle. Evicting a closing session costs one probe
  per row it holds and no scan. The row frees with its eviction or Node
  teardown.
- **Per-session row chains**: `row_chain.Chain`, whose heads
  `membership.chainsOf` finds, threads each session's rows, gifts, promises,
  and proxy recipients so a close visits only its own. On a 64-bit target the
  links add 16 bytes to a route row (40), a pending withdrawal (64), and an
  inline Passable batch (304), 32 to each batch gift (168), batch promise
  (160), and promise proxy (80), and 48 to each proxy recipient (112, with
  its window state), each held by `row_chain.holdSize`. The seven heads in
  `Chains` take 88 of the slot's 120 bytes (`slot_struct_budget_bytes`), and
  `Node.removing` adds one pointer. Linking, unlinking, re-keying, and
  draining allocate nothing.
- **Deposit-gift tree**: `handoff_gifter.prepareDepositGiftInBatch`, over
  `model.cloneMessage`. One owned deliver per handoff deposit, built from the
  borrowed gift id and reference, because lowering and shortening rewrite its
  reference slot in place, the prepared token outlives the call while the Node
  stages the recipient, and commit records exports from the same tree. Freed
  at commit or abandonment.
- **Handoff canonicalization**: one owned signing-domain buffer per certificate.
  An immediate withdrawal never owns the inbound tree. A forwarded give
  carries its exact signed Syrup envelope on both codecs, so receive bypasses
  typed hints. A give built from typed fields renders that envelope into
  scratch freed before return, in `encode_records.encodeHandoffGive` on Cap'n
  Proto. Cap'n Proto's lazy hints project into bounded scratch too: once
  per certificate in `canonical.zig`, shared by both render passes, once
  per pass in `signing.writePeerLocatorRecord` when a decoded hinted locator
  is re-encoded (the one allocation the Syrup measure pass makes), and once
  in `encode_records.encodePeerLocator` on Cap'n Proto.
- **Gift registry**: `engine.bootstrap.gifts.GiftRegistry`. A lazy per-`Peer`
  owner keeps rows on the gpa with precise frees, **never a bump arena**, which
  cannot reclaim an overwritten row and would leak every re-deposit.
  - Whole-row requested bytes (map key/slice, payload tag, opaque id,
    provenance, and variable owned reference data) are admitted before
    allocation or authority adoption, then charged exactly through replacement,
    withdrawal, and teardown.
  - The outbound message is built and queued before an infallible commit removes
    the gift, so queue OOM leaves it retryable.
  - **Because a consumed row is gone, the row count _is_ the live-gift count**,
    so `max_deposited_gifts` needs no parallel counter.
    `max_deposited_gift_bytes` owns cumulative retained size.
- **Swissnum miss diagnostic**: `resolveForSwissnum` (`engine/bootstrap.zig`).
  One string dupe on the unknown-name break path, because the diagnostic must
  outlive the resolving frame and `send` frees the resolution it rides in. The
  fulfill arm is POD and allocates nothing.
- **Parked withdraw**: `Peer.pending_withdraws` (ADR-0039). One compact verified
  claim per early `withdraw-gift`, retaining neither signature, exporter locator,
  receiving names, nor signed envelope. Bounded by `max_pending_withdraws` and
  the session's `max_frame_bytes`. Refusing the early withdraw instead would
  break the deposit-may-arrive-second contract the upstream suite pins.
- **Handoff change seats**: `Peer.handoff_changes`. One `HandoffDependency` per
  parked group, reserved when the group parks, kept at its high-water until
  the session's withdraws clear, and bounded by `max_pending_withdraws`. A Node
  wake marks a reserved seat and allocates nothing.
- **Handoff coordination**: `Node.handoff_waiters`. Scheduler state, never
  authority. **The fixed-size 128-bit BLAKE3 gift tag is what keeps a
  partner-chosen gift-id length out of coordination state**. Signed bytes stay
  the authority, so a collision costs one bounded retry. Deposit and close
  notification allocate nothing after the first group.
- **Redeem dial parts**: `Node.stageDial`. Parse the exporter URI once
  into identity and dial parts, keep no verbatim URI, and carry only the ticket
  in `Node.Action.dial` / `HostAction.dial`. An unparseable locator fails closed
  with no staged heap. **No re-parse anywhere on the redeem dial path.**
- **Redeem failure detail**: `redeem/dials.failed` stages one detail copy per
  waiter. `withdrawals.queueFailure` copies one detail per completion.
  `Broken.bounded` retains a UTF-8 prefix within its named diagnostic capacity,
  including the wire label. `FailureReason` stores provenance beside its ownership tag,
  preserving the Node footprint.

  Allocation failure keeps the typed cause. Wire rendering uses a stack buffer.
  Retained Host `FailureText` is 260 bytes.
- **Restoration diagnostic retention**: `Call.restorationFailed` copies the
  Host's rendered inner reason into the bounded working arena before the
  restoration owner retires. Its typed cause survives allocation refusal.
  The outer label renders at the text boundary. `Call.refusal` and
  `Call.restoration_failure` retain independent candidates; settlement selects
  the candidate matching the returned error. Their inline cost is included in
  the enclosing operation's `@sizeOf` accounting. Each candidate allocates at
  most once in the bounded call arena.

### Actor layer

The [actor inventory](references/actors.md) owns delivery, reply, state box,
and actor root costs.

### Transports, loops, and streams

The [transport inventory](references/transports.md) owns spill, loop,
resident, and stream costs.

### Host tier

The [Host inventory](references/host.md) owns runtime handles, value projection,
session routing, and capability custody costs.

### Named deferred costs

These costs are named, not forbidden. Relocating one does not delete it, so
the name stays here.

- **Binding ended-session observation**: `glowcap_host_session_lifecycle_state`
  lends one call-scoped `u32` projection to a Python, TypeScript, or Racket Host
  whose action drain failed. The query finds the sessions that ended with their
  CLOSE undelivered. Rust asks there and in `handshake_live`, on its stack. No
  feed asks it, and no session retains another field. The declaration owns the
  scratch-lifetime derivation.
- **Binding dial OS-connect string**: each binding decodes `host` and
  `addresses` once after `glowcap_host_plan_dial`, because the OS connect API
  needs a language string. A second rematerialize of the same view through
  `readMemory` / `string_at` / `bytes<-c` is forbidden.
- **Rust received capability custody**: `gc::owned_guard` allocates one shared
  guard for each owned C occurrence, including local callback observations.
  Clones share that guard. Independently received equal ids keep distinct
  C retains. Its declaration owns the lifetime and cycle derivation.
- **Rust unexposed outcome custody**: `VowOutcome` in `host/vows.rs` holds one
  inline Weak Host owner until observation or capability classification accepts
  the value. On 64-bit Rust, row storage stays 96 bytes and channel payload
  grows 8 bytes. There is no new allocation. Only discarded manual values take
  the cold `gc::discard_unexposed` walk, parking occurrences in the existing release
  queue without allocating guards. The declaration owns the lifetime derivation.
- **Binding outbound flush copy**: TypeScript, Python, and Racket copy
  managed-frame bytes and release before the async write. Rust holds the frame
  across it. Language and lifetime forced: no change without a hold-across-await
  proof. The C descriptor keeps its Zig `Frame` owner inline and allocates
  nothing. Each copying binding reuses one descriptor/prefix scratch set per
  serialized Session drain, so only the named payload copy remains per frame.
- **TypeScript FFI connection write copy**: `AsyncFfiWriteQueue` snapshots a
  caller-owned frame before off-thread TCP, inproc, or onion FFI can borrow it.
  No single frame or admitted set may cross the connection's frame-scale byte
  waterline. Later writes are refused until ownership retires, and a separate
  <!-- value ../../../bindings/ts/runtime/transport/ffi_frame.ts maxPendingWrites -->16<!-- /value -->-write cap keeps zero-length calls from retaining an unbounded promise
  chain.
- **Racket inbound `pin-immobile`**: every `feed_bytes` path pins the buffer
  into collector-immobile memory first. The tail lives in the core session, so no
  binding-side coalesce rides on top.
- **Wasm linear-memory boundary**: `bindings/ts/web/adapter.ts` (ADR-0034).
  JavaScript cannot lend wasm a view, so every buffer argument pays one copy in
  and each `outBuffers`-marked out-parameter one copy back. **Do not delete the
  memoized re-stage's resync as an optimization**. Staged copies retire two
  outermost-call windows later, because a call's returned views alias its staged
  inputs.

The [Loam inventory](references/loam.md) owns durable storage, hosted calls and
C/Rust projection costs. The [Rooms inventory](references/rooms.md) owns
managed session execution and archive retention costs.
