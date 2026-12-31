# test/

The Zig test tree, one directory per layer under `src/`, plus Bend laws,
`oracle/` for the protocol corpus and scenario drivers, `support/` for shared
fixtures, and the crash and fault suites at this level. The
[tests rule](../.agents/rules/tests.md) places a new test.

## Bend proofs

From the repository root, run
`.agents/skills/work/bin/glowcap-dev python3 ci/gates.py run bend-proofs`.

### OCapN across a route

The [conformance manifest](../docs/ocapn-conformance.md#bend-law-coverage)
distinguishes the pinned drafts, the properties of these models and the
behavior exercised on each wire profile.

| Boundary | Quantified contract | Implementation witness |
| --- | --- | --- |
| [Opening](engine/opening_laws/LAWS.bend) | Reversing the peers preserves the session transcript. Both hello orders gate bootstrap. | [Abort probe](../conformance/ocapn-conformance/handshake_abort_probe.py) and [draft review](../docs/ocapn-conformance.md#draft-review) |
| [Channel](net/channel_laws/LAWS.bend) | Every finite delivered prefix has participant provenance and FIFO order. Eventual delivery assumes continued service. | [Netlayer](net/netlayer_test.zig) and [onion](net/onion_control_test.zig) |
| [Value passage](model/passage_laws/LAWS.bend) | Recursive observations survive routes and field permutations. JSON projection preserves representable data. | [Equality](model/equality_test.zig) and [struct order](codec/syrup/struct_order_test.zig) |
| [Notation](codec/syrup/notation_laws/LAWS.bend) | Framing composes across continuations. The [canonical ordering model](codec/syrup/notation_laws/order.bend) compares adjacent and all-pairs checks on encoded spans. | [Syrup decoding](codec/syrup/decode_test.zig) |
| [Handoff](engine/handoff_laws/LAWS.bend) | Both authorizations, session binding and freshness govern a gift. Deposit and claim can arrive in either order. | [Handoff](session/handoff_test.zig) and [gift order](driver/core_host/gift_order_test.zig) |
| [Pipelining](session/forward_laws/LAWS.bend) | Queue transfers conserve every occurrence across arbitrary chains. A terminal outcome owns later work. | [Remote forwarding](engine/peer/pipeline_remote_forward_test.zig) and [failure](engine/peer/pipeline_undeliverable_test.zig) |
| [Answer batches](session/answer_batch_laws/LAWS.bend) | For any observed slot, duplicates reject the batch and invalid entries preserve its incarnation. | [Answer release](session/answer_notification_test.zig) |

### Rooms bot management

The [confirmation laws](rooms/admin_laws/LAWS.bend) compare the commands released
over arbitrary histories with the proposals the owner approved. A later reply in
the same opening can release the exact action, name and role once. Queued approvals
cannot release a new proposal. Cancellation, replacement, expiry and restart invalidate it.

The same book settles a deletion: no volume left ends it, or leaves a directory the controller
could not remove. Any volume Docker may still hold leaves the deletion incomplete and the name
retired, on a first attempt and a resumed one alike.

Both health checks must rule out active work before a destructive action. The [host scenario](../tools/check/deployment/admin.py)
checks session evidence, journal dismissal and which Compose projects change.

### Rooms bot answer writes

A blocked stdin batch expires independently of the ordered stdout publication
buffer. Failure at the front releases the queued receipts even when the front
write has no receipt of its own. The writer uses an admission-time deadline
and closes the stream on a partial write. The law assumes the timer and writer
are polled. The existing closed-input and publication-order checks exercise the
Rust path.
[Answer write laws](rooms/answer_write_laws/LAWS.bend)

### Rooms bot asker grace

Before the hard deadline, only a fresh confirmation of the same offline
stamp authorizes an early decline. A terminal request cannot decline twice.
Advancing the queue additionally requires the harness and delivery to settle.
The room-state and paused-clock checks exercise the Rust paths.
[Asker grace laws](rooms/asker_grace_laws/LAWS.bend)

### Rooms direct send settlement

Closing a DM during settlement can remove a dead line handle from a confirmed
unresolved receipt. The posted identity and file outcome survive. Every
terminal receipt, including a terminal unknown outcome, is immutable, and
recovery never dispatches the post again. The managed process checks exercise
text and file settlement after Close.
[Direct settlement laws](rooms/direct_settlement_laws/LAWS.bend)

### Rooms scrolling at the end

A reader at the end of a conversation is on its new end after any history of
content that grows or shrinks. Any scroll up leaves the end, and content that
lands below never moves a reader who left. A scroll down that stops near the
end is kept there again. The laws hold for every distance that counts as near.
The page checks exercise the browser's own scrolling, layout and gliding.
[Scroll end laws](rooms/scroll_end_laws/LAWS.bend)

### Rooms join card

The card is orange exactly when its button says Connect. A connected directory
is joined, and any other is connected first, except this server's own while the
server is reached and a home elsewhere that has not failed. The card check runs
every phase of every kind of directory.
[Join card laws](rooms/join_card_laws/LAWS.bend)

### Rooms operator batches

Every ticked row is counted once as gone, kept or not reached. Splitting the
rows into batches changes neither which rows are tried nor where the run stops,
and the page believes every receipt the directory can give. Rooms travel alone,
because one sent with others could hide its unfinished cleanup. The Rust and
page checks each exercise their half.
[Chosen row laws](rooms/chosen_rows_laws/LAWS.bend)

### Rooms operator filters

An answer that a filter leaves out stays out wherever its term stands. A term
for another list changes nothing. A filter that spares occupied rooms never
matches one, so an act on every match cannot reach a room that somebody is in
when it reads the list.
[Operator filter laws](rooms/operator_filter_laws/LAWS.bend)

### Rooms conversation lanes

A started or restored delivery blocks its lane until release. Holding
triggers in several batches leaves the same unheld suffix as holding them
together. Rust exercises both admission paths, the exact cursor, and
selection across busy and idle conversations. A halted turn keeps its place
ahead of newer work until it completes.
[Lane laws](rooms/lane_laws/LAWS.bend)

### OCapN Viz timeline bounds and row order

A bound starts with an inherited value until explicitly edited. The most
recent edit determines the value and sets the explicit flag for any edit
history. TypeScript exercises construction and successive edits.
[Temporal bound laws](ocapnviz/temporal_bound_laws/LAWS.bend)

Matching rows follow the override. Unknown and repeated IDs add no rows,
and unlisted rows keep their insertion order. TypeScript checks the real
array and override boundaries. [Row order laws](ocapnviz/row_order_laws/LAWS.bend)

### Rooms bot reach

A `safe` bot's agent asks for one tool use at a time, and the message that
led it to ask is no part of the request. Bend checks that the bot's rules
admit exactly what the bot guide promises, and that everything the agent
ran over any number of turns lies inside it. A Rust test holds the rules a
safe launch asks for to the law's list, and recordings of a safe run show
Claude Code refusing what the rules leave out.
[Reach laws](rooms/bot_reach_laws/LAWS.bend)

### Rooms bot workspace

The saved directory reaches every room and DM across restarts. Clearing that
setting restores the current conversation's own directory. Bend checks that
checkpoints survive those changes and that writes preserve other tasks
and refuse stale revisions. The Rooms process witness exercises the checkpoint
command in two rooms and a DM around a bot restart and a directory reset.
The process checks also cover handle admission, exact revision replay, and
refusal after a Rooms link replacement.
[Workspace laws](rooms/bot_workspace_laws/LAWS.bend)

A bot-wide agent session keeps its provider identity while each turn's
authority and Rooms view belong to its own route. A newly opened provider
thread needs a saved session ID before Rooms can send its first prompt.
The live witnesses check process reuse across a room and DM, resume after
restart, stale action refusal, and refusal to send a prompt after a failed
session save. [Admission](rooms/bot_workspace_laws/ADMISSION.bend) checks
the result after any number of busy observations, including shutdown,
durable cancellation and expiry as the lease becomes available.
[Session laws](rooms/bot_workspace_laws/SESSION.bend)

### Binding memory waits

The [clock laws](bindings/memory_wait_laws/LAWS.bend) bound the delay a
binding requests after the Host gives it a deadline. A stopped event loop
can still dispatch the timer late. While a failed drain waits for its
retry, another drain cannot spend that delay. The
[writer](../bindings/proofs/memory_wait/WRITER.bend) must register before
it reads the clock because that very call can deliver the FLUSH it needs.

The [Rust transport tests](../bindings/rust/src/session_tests/pressure_close.rs)
exercise the handoff after a pressure abort. Once the last write has
flushed, the writer must be able to reclaim a parked reader even if the
peer stays silent. A peer that keeps sending cannot extend the deadline.

### Binding secondary failures

Cleanup preserves the primary error and retains the earliest eligible
secondary failures in order. Its reported count includes failures beyond
the retention limit and saturates at `Number.MAX_SAFE_INTEGER`.
TypeScript checks error identity, limits and asynchronous cleanup.
The [secondary failure laws](bindings/secondary_failure_laws/LAWS.bend)
also cover a browser store that rolls back a creation at quota. Recovery
must report the original cause even after a later operation fails.

### Spill growth

During an append-only run of non-saturating growth, the sum of old capacities
stays below the current capacity. That bounds bytes a relocating allocator
might copy. The Zig test checks the growth rule and counts actual allocation
events. [Growth laws](foundation/spill_laws/LAWS.bend)

### Stored-resolution releases

The last stored-resolution hold releases the parked retains. Bend checks
that releasing the application retain before or after that drop pays the same
total. Zig exercises a single hold and repeated mentions with release before,
between, and after owner settlement across both profiles and codecs.
[Release laws](engine/held_resolution_laws/LAWS.bend)

### Loam recovery

When a commit advances the revision, its stamp identifies one ticket by
store, incarnation, revision, and sequence. Bend proves uniqueness and the
classification of matching, unchanged, stale, and exhausted tickets.
The same book follows the byte count and the collection loan through
recovery. Only the original writer's receipt can settle a pending charge.
Zig checks the metadata, revision boundaries and transaction outcomes.
[Recovery law](loam/core/recovery_laws/LAWS.bend)

### Loam resource scope

Exact selections depend on resource identity. Subtree scopes depend on
ancestry at a validated graph revision. Bend checks that subtree narrowing
preserves containment and that finite selections grant only covered
members. Zig exercises reparenting, grant checks, and reuse of a retired
resource slot.
[Scope laws](loam/access/scope_laws/LAWS.bend)

### Loam policy laws

A delegated permission survives exactly when every grant carries it.
Intersection preserves prerequisites. A child bound fits a chain exactly
when it fits every parent, including the starting grant.
The [permission laws](loam/access/policy_laws/LAWS.bend) and
[bound laws](loam/access/policy_laws/bounds/LAWS.bend) cover both cases.

Zig tests exercise the permission masks and prerequisite edges together.
The gate compares Zig’s policy bounds with Bend for each ordering and each
combination of absent bounds, using zero and the largest `u64` as witnesses.

### CapTP answer lifetime

The first fulfillment or break fixes a promise's outcome. Reusing a wire
position starts a fresh answer. An accepted notification can outlive the
position and still settle its own answer. Bend checks arbitrary sequences of
settlement attempts and gaps between stamps.

A route must reach the right
incarnation within the hop budget. A stale intermediate link cannot deliver
to a reused slot. Zig exercises both profiles and
a detached settlement after position reuse.

The [answer laws](session/answer_laws/LAWS.bend) also cover how the collector
divides work between the answer table and its queue. The
[projection test](session/answers_slot_test.zig) checks which promises survive
for all 512 ways to link three promises to one another or a terminal value
and give any subset of them outside owners.

### Loam collection schedule

A full store with only live records should not trace them on every commit.
The [schedule laws](loam/core/schedule_laws/LAWS.bend) cover when to try
again and how much work to do. A refused step gets smaller until it reaches
one. At that point the collector waits for a commit or more room. A
larger quota helps only if usage grows by less, unless the store also
raises the collection allowance. Zig checks the scheduler over short
histories of commits, refusals and completed steps.

Only the attachment that asked for collection can stop it. If a step is
still running, its attachment holds the schedule until the store is idle.
A retry after a handoff must fit the new budget, even when the previous
collector tried a larger step.

### Loam pages held back

A disk engine holds pages back for the pages a delete writes, and gives the
pages a batch freed to the batch after the next. Bend proves that while one
batch writes no more than a share of them, the next batch always finds a
share free, and that the pages free or about to be never fall. Zig runs the
size account against an engine that returns pages that late, and holds one
LMDB delete under a share.

The [held-back laws](loam/core/held_back_laws/LAWS.bend) also cover a
disk that fills while a collection is running. A delete can still use its
share when it fits. Pages the collector has borrowed count against the
space left on disk.

### Loam reference window

A windowed append adds one reference and drops what the window no longer
keeps. Bend proves that an append with room drops nothing, that one past the
window drops exactly the excess, that a window of nothing is refused, and
that the fields left are the newest in their order. Zig appends two
alternating references through a hosted content and compares each list
with the one before it.
[Reference window laws](loam/access/reference_window_laws/LAWS.bend)

### Loam call allocation

Each positive allocation spends a request slot and at least one byte.
Bend checks that the aggregate allowance covers every partition within
the byte and request limits, and charges padding only for possible
requests. Zig measures the physical backing, alignment, and scratch lifetime.
[Allocation laws](loam/hosting/allocation_laws/LAWS.bend)

### Export range disjointness

Bend proves that adjacent half-open ranges share no position. The Zig tests
check node assignment and the bounds on fresh exports.
[Export range law](engine/export_range_laws/LAWS.bend)

### Handle generations

The [handle laws](foundation/handle_generation_laws/LAWS.bend) show why
reusing a slot can’t wake its new occupant and why retries wait for the
next pass. The [Zig tests](foundation/handle_table_test.zig) cover the
final two generations and all 4,096 combinations of replacement and retry
across six registrations.

### Pressure limiter

New work stops at the soft limit. An owner can also set a lower ceiling
on an individual request. The [pressure laws](foundation/pressure/limiter_laws/LAWS.bend)
cover both ceilings and how far the count must fall before a request fits.
When a store changes its limits or recounts, its kept bytes and the pages
on loan to collection each have to fit their own allowance.

Zig walks every state reachable with small limits. A separate sweep checks
both ends of the integer range against a wider counter. It compares the
answer and all the counts after each request, including refused changes.

The [allocator laws](foundation/pressure/allocator_laws/LAWS.bend) cover
what stays charged when a child cannot supply a block or grow it. Zig
forces the child to fail both in-place and moving resizes, then checks
the original bytes and the charge. The Host tests open a session across
a range of hard limits and check the count after teardown.

### Pressure heap

Bend proves that no history of cuts, joins and frees loses a byte of a pool
or leaves two free neighbors, and that freeing every block in use, in any
order, gives back the pool it began as. Within one class width, a search
finds only blocks large enough. The Zig test exercises the free lists, the
class ranges, large blocks and lent blocks.
[Heap laws](foundation/pressure/heap_laws/LAWS.bend)

A heap held to a ceiling takes no pool past it in any history, and holds no
more than its recent peak and the empty pools it keeps. A large block it
refuses leaves it as it was. A freed block the
heap keeps is taken only at its size, never twice, and costs no refusal. An
allocation has a place exactly when the heap serves it, two have places
exactly when the heap serves one and then the other, and no pool is
taken while one is empty. A block costs no less than its bytes, and the
room a limit keeps holds two frames and a head in pools of their own at
every frame cap and in every order.
[Holding laws](foundation/pressure/heap_laws/HOLD.bend),
[serving laws](foundation/pressure/heap_laws/SERVE.bend),
[list laws](foundation/pressure/heap_laws/LISTS.bend) and
[cost laws](foundation/pressure/heap_laws/COST.bend)

Over a heap the count is what the live blocks cost through any history of
allocations, resizes and frees. A refused allocation stays ahead of new
work until one as large is made or the owner forgets it, a smaller one does
not end the wait, and work that frees starts none.
[Allocator laws](foundation/pressure/allocator_laws/LAWS.bend)

### CapTP session abort

A partner abort breaks a pending promise with its cause and preserves an
outcome the caller already observed. The closed session stays closed across
later settlements and refuses delivery. The driver fault test witnesses
the caller outcome, and the wire probe exercises abort during setup.
[Abort laws](engine/peer/abort_laws/LAWS.bend)

### CapTP listener claims and notifications

A next-profile listener follows a same-peer promise without notifying its
resolver. A remote shortening or terminal outcome concludes the listen and
notifies only modes that requested it. The pipeline tests witness same-peer
chains and mode selection. The listener tests exercise publication and
release of the resolver reference.

On the sending side, the first listen claims shortening, later claims may
fill the unused settling slot, and duplicate live claims are refused. The
[Zig comparison](engine/listen_laws/table_test.zig) calls `Session.recordSend`
for every reachable claim set and mode on a live imported promise. Each row
compares admission and both the reserved and retracted claims with Bend.
The resolver scenarios cover answer positions, listener reference counts
and position reuse.
[Listener laws](engine/listen_laws/LAWS.bend)

### CapTP delivery results

A one-way delivery creates no result slot. A resolver-only delivery keeps a
private result, while a pipelined delivery uses the requested wire position.
Even when the numeric values coincide, a wire answer descriptor cannot name
the private result. The next wire suite exercises resolver-only callbacks
and the Zig allocation tests exercise refusal before publication.
[Delivery laws](session/delivery_laws/LAWS.bend)

### OCapN locator identity

Peer identity depends on the transport and designator. A sturdyref also
identifies an object by its Swiss number. Changing hints alone preserves
identity. Rendering a record as validated URI components and parsing it
back preserves the object path and routing data. The Zig equality checks
exercise the byte comparisons.
[Locator laws](model/locator_laws/LAWS.bend)

### OCapN peer URI authority

Under the [peer URI draft](../conformance/ocapn-spec/upstream/draft-specifications/Locators.md#uri-serialization),
the final literal dot separates the designator from the transport. The model
keeps percent escapes opaque until after the split and refuses empty
components. The Zig URI tests exercise escape decoding and raw syntax.
[Peer URI laws](model/locator_uri_laws/LAWS.bend)

### OCapN Float64 equality

The [Model draft](../conformance/ocapn-spec/upstream/draft-specifications/Model.md#float64)
gives every NaN one equality class. Finite values retain their IEEE fields,
including the sign of zero. Infinities retain their signs. The Zig equality,
hash, and codec checks exercise the concrete representation.
[Float64 laws](model/float64_laws/LAWS.bend)

### CapTP export release vectors

`op:gc-exports` pairs each position with one positive wire delta. The laws
refuse unmatched entries and zero deltas after any valid prefix. The Zig GC
tests exercise vector validation, table authority, and arithmetic overflow.
[Export release laws](session/gc_export_laws/LAWS.bend)

### Syrup leaf byte boundaries

The [Notation draft](../conformance/ocapn-spec/upstream/draft-specifications/Notation.md#string)
counts bytes for String, Symbol, and ByteArray. Once the header is read, a
successful read preserves the chosen kind and leaves the exact suffix.
A short body is refused. The Zig codec checks exercise header parsing and
UTF-8 validity. [Leaf laws](codec/syrup/leaf_laws/LAWS.bend)

### CapTP descriptor roles

Sender and receiver exchange near and far references while preserving their
wire roles. Targets and listener destinations occupy disjoint roles. A
question stays addressable through settlement until its row retires. Zig
exercises both receive representations and verifies refusal before an
answer is installed or an import is introduced.
[Descriptor laws](session/descriptor_laws/LAWS.bend)

### One row under either codec

A reference that names a session row is a table and a position. Under both
codecs the receiver reads the sender's export as its own import at the same
position, and an answer as the same answer. Sending it
back under either codec returns the row. Zig carries each reference through
both codecs and back at positions up to the largest a frame can hold.
[Reference row laws](codec/reference_row_laws/LAWS.bend)

### Table authority

A partner calls one of a peer's exports only while it holds a mention the
peer sent, and sends to an answer only while its own question there is live.
For every history, the row the session holds equals what its accepted steps
account for, and a refused step changes nothing. Nothing a partner sends
alone is accepted. Zig runs every history of up to seven steps on a session
in both profiles, for an export, an import, and an answer position.
[Table authority laws](session/table_authority_laws/LAWS.bend)

### CapTP slot settlement

Fulfillment and break preserve the mint and position. A terminal binding
refuses a second settlement. The wire projections follow the mint and binding.
Zig exercises the transition paths and checks the encoded projections
against the protocol corpus.
[Slot laws](session/slot_laws/LAWS.bend)

### Negotiation laws

Swapping peers preserves candidate order at every rank. The selector chooses
the lowest combined rank for each eligible version and codec. Wire IDs
break ties. Peers intersect their offered features before applying profile
restrictions. Zig checks packed values and built-in offers in both orders.
The pairing tests exercise the handshake.
[Negotiation proof](engine/negotiation_laws/PROOF.bend)

### Peer outbound waterline

Ordinary producers need space below the waterline. A staged carrier's replacement
can finish at the waterline if its own charge fits. Repricing accounts for the
new carrier and preserves unrelated charges. The release seats that calls in
flight reserve charge nothing, so they never close the queue, and a release
is charged once when it is queued. Zig runs admission and drain
across both profiles. [Waterline laws](engine/peer/waterline_laws/LAWS.bend)

### Queue capacity and reference releases

A charge fits the remaining space exactly when the new total fits the cap.
For one CapTP position, a sequence of releases fits the releasable count
exactly when its sum fits. Applying those releases leaves the same releasable
count as subtracting the sum.

Relay input charges the live suffix. Gift admission checks the remaining
rows plus the replacement. One Bend law checks the capacity after either
operation removes the old charge.
[Accounting laws](support/bounded_arithmetic/LAWS.bend)

### Stream framing

Once the body length is known, Bend proves that splitting the input into
chunks preserves consumption and whether the body is incomplete. Zig checks split
prefixes, the body, where the next frame begins, and which buffer lends
the result. [Body boundary law](foundation/stream_framing_laws/LAWS.bend)

### Actor proxies and turn budgets

An invocation reaches its target only when every proxy allows it. A revoked
caretaker blocks its entire path, and a verb grant leaves direct invocation
outside its authority. [Proxy laws](actors/ocap_laws/LAWS.bend)

For a fixed queue, splitting a turn budget leaves the same work pending.
Retrying an exhausted epoch leaves that work queued. The Zig tests exercise
both drive paths and observe the turns that actually commit.
[Turn budget laws](driver/turn_budget_laws/LAWS.bend)

Sessions that wait for memory are offered room in one pass that starts at
the turn. Bend proves that the pass offers every session once, and that the
session offered first is the last one the next pass offers. Zig reads the
order of four sessions from the Host's flush actions.

At expiry the Host can skip sessions with no work left. The
[memory turn laws](driver/memory_turn_laws/LAWS.bend) compare that walk
with a full pass. Both must visit the same sessions in the same order for
each job, checking waits, tracking queued output and reclaiming buffers.
A session can need all three. Zig checks the actual iterator against the
history of refusals and retries. Choosing a session to close still takes
every live session into account.

A session waits for memory when the Host's limit refuses its input, the
buffer its transport reads into, or the buffer for its next sealed frame.
Each of the three is marked by itself. Bend proves that the end of one wait
ends no other, that a frame read ends the waits for input and its buffer and
leaves output waiting, and that a cause which stays refused runs out
whatever else happens to its session. It proves that no wait runs out within
one patience, that ending a session leaves no wait due, and that held input
always has a time to be offered again.

The [session selection laws](driver/memory_wait_laws/LARGEST.bend)
check how much output remains after any sequence of drains and refills.
They check that replies owed to a partner alone never spare its session.
They prove that choosing a quiet session leaves the required margin in
the estimate and neither preference can displace a session twice its size.
On a quick return to pressure, the smaller close must give up fewer bytes
than the Host has already recovered during this wait.
The same book proves that checking the floor in parts admits exactly the
sessions that fit when counted in full.

The [input laws](driver/memory_wait_laws/INPUT.bend) cover refused opens
and frame admission. Reserving the rest of a read can leave too little
room to answer its first call. The caller can retry with the same bytes
in order. A release needs no room for a reply.

The [wait laws](driver/memory_wait_laws/LAWS.bend) cover the retry order.
The [final decision](driver/memory_wait_laws/FINAL.bend) depends on which
waits survive that retry. If the last one clears, nobody closes on that
deadline. Zig replays a read buffer arriving between expiry and the next
action, both alone and with other input still waiting. If the last writer
succeeds, the Host must still find a reader waiting in an earlier slot.

The [history laws](driver/memory_wait_laws/HISTORY.bend) follow every
finite sequence of callbacks, clock readings, drains and releases over
any number of slots. At each step a second model counts every expired
cause. Both must agree on the next state and on every close and release.
Replaying those signals alone must account for the outstanding close.

Once a wait expires, a reader needs at most two eligible drains. A
writer may need four turns to deliver the batch, start its clock, reach
the deadline and drain again. Other callbacks cannot extend that count.
The driver still has to supply those turns. The model takes clock
expiry, release identity and the winner’s liveness as inputs.

Zig also checks the choice between live sessions, a refused write buffer
and a closing session whose memory has yet to come back. It checks the
Host's wait against the laws and verifies that the runtime can act on
each memory deadline it reports.

A write can be lost because the partner closed first, while the abort the
partner sent is still waiting to be read. Bend proves that an abort behind
any number of lost writes is what the close reports, and that a wire which
lost a write and read no abort reports the write whether it closes at its
stream end, at its close time or at a failed read. A wire that waits for
memory at its partner's stream end closes clean once there is room and timed
out at its close time. No wire whose close time runs is open past it. Zig
drives one wire down each path.
[Lost write laws](driver/lost_write_laws/LAWS.bend)

### Driver dial plans

Signaling and rendezvous require a key and follow the selected transport
profile for every address hint and posture. A key locator publishes the
signing key and the complete caller-supplied address hint. Zig checks key
parsing, built-in profile dispatch, and publication with and without hints.
[Dial plan laws](driver/dial_plan_laws/LAWS.bend)

### Crossed hellos

For distinct Public Identifiers, each peer keeps the connection opened by
the higher-ranked peer. A tie aborts the inbound connection at each seat.
Zig checks the matching and lifetime of dial registrations and exercises the
comparison on identifiers that differ at the first and last bytes.
[Crossed hellos laws](driver/crossed_hellos_laws/LAWS.bend)

### Loam receipt windows

Only the next sequence can start a new operation before exhaustion.
Eviction moves the floor and shifts the surviving receipt indices. Bend
checks those rules. Zig checks the exact receipt for each retained sequence.
The [mutation test](loam/access/mutation_test.zig) disconnects a caller at
four points from submission to reply. Whether the first write reached the
store or not, recovery and two retries together must leave one committed edit.
[Retry laws](loam/access/retry_laws/LAWS.bend)

## Pressure histories

The [driver fuzz tests](driver/pressure/fuzz_test.zig) vary which sessions
wait, when each buffer becomes available and how much output stays queued.
A second clock drives a wire after its partner leaves. If room returns in
time, the partner must get every answer in order. Otherwise the original
close deadline still applies.

The [allocator tests](foundation/pressure/fuzz_test.zig) compare a live
heap with the intervals and charges of its outstanding blocks. A wider
integer model checks changes to the limits. The [store tests](loam/core/fuzz_test.zig)
follow collection, deletion and recovery. Two [attachments](loam/hosting/fuzz_test.zig)
compete for one collection schedule, including while a batch is open.

Run `zig build test -Dtest-filter='fuzz: pressure'` to replay the starting
cases. `zig build fuzz` mutates each target separately. The TypeScript
tests generate their own repeatable sequences for timers, drains, sealed
writes and secondary failures. Bend checks the general rules. These
bounded runs check how the implementations apply them.

## Fuzz regression inputs

Each layer's `fuzz_regressions/` holds one file per fuzzer finding: a byte
string the fuzzer built that crashed a decoder or leaked memory. The ordinary
test suite replays each one, so a bug the fuzzer found once cannot return
unnoticed. The files are generated and not meant to be readable.

To add a finding:

1. When `zig build fuzz` reports a crash, copy the input file its report
   names into the layer's `fuzz_regressions/` directory.
2. Add the file to `regression_seeds` in that layer's `fuzz_test.zig`.

`zig build source-check` fails if a file there is not listed, since an unlisted
file is never replayed.

When one directory serves more than one fuzz target, each target has its own
seed list, and a file's name starts with the name of its list followed by a
dash. Targets take different kinds of input (a saved completion schedule means
nothing to a frame reader), and the check cannot read the bytes, so the name is
how it tells them apart.

The files are framed the way the replay expects, as a little-endian length then
the bytes, so they are embedded directly without the `seed` helper that the
corpus under `oracle/corpus/` needs.
