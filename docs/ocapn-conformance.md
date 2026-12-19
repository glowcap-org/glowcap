---
type: living
description: Reviewed draft sections and upstream test sources with adoption states and evidence for each claimed profile.
sources:
  - resource: /conformance/ocapn-spec/upstream/draft-specifications/CapTP Specification.md
  - resource: /conformance/ocapn-spec/upstream/draft-specifications/Model.md
  - resource: /conformance/ocapn-spec/upstream/draft-specifications/Notation.md
  - resource: /conformance/ocapn-spec/upstream/draft-specifications/Locators.md
  - resource: /conformance/ocapn-spec/upstream/draft-specifications/Netlayers.md
  - resource: /conformance/ocapn-conformance/upstream/
  - resource: /tools/check/source_check/docs/ocapn_conformance.zig
---

# OCapN conformance manifest

Each row records the adoption state of one draft section or upstream suite
source against the pinned upstream text. That pin tracks reviewed
upstream text independently of what glowcap implements, so moving it changes
neither the opening grammar nor the Goblins interoperability target.

- **Profile** names the wire profile the state applies to: `1.0`, `next`
  (`glowcap-next`), or `both`. A section whose row names only `next` keeps its
  Goblins-compatible shape on `1.0`.
- **State** is one of:
  - **adopted**: the profile implements the reviewed text, Evidence lists the
    build steps that exercise it, and Decision is `none`.
  - **deferred**: a deliberate exception. Decision names the repository
    Markdown file that owns the reason and the condition for reconsideration.
  - **pending**: implementation or proof remains. Decision names the file that
    owns the work.
- **Evidence** is `none` for deferred and pending rows, because a passing
  baseline check does not prove the deferred or pending behavior.
- **Text** is the first 12 lowercase hex characters of SHA-256 over the
  section, from its heading to the next first- or second-level heading,
  without trailing newlines. A suite row hashes the whole file the same way. A
  draft section that upstream removed keeps its row with Text `removed`, and
  its state records whether the profile has stopped accepting and emitting it.

`zig build ocapn-adoption-check` holds both tables complete and current.
`source-check` runs the same validation, and the TCP and onion suite steps
require it before starting a peer. A green check proves the accounting is
complete, not that any behavior conforms. Every build step a row names must
appear in `docs/build-steps.md`.

## Updating upstream references

1. Advance the spec or suite submodule, then run
   `zig build ocapn-adoption-check`.
2. Read every section or suite source the check names, including shared
   setup when no test module changed.
3. Update each affected row's state, evidence or decision, and fingerprint.
   Remove an obsolete suite row only after accounting for its lost coverage.
4. Run the evidence for adopted behavior and the baseline Goblins checks.
   Record an incompatible test as a deferral with its reason, never by
   dropping it.

## Bend law coverage

The [Bend proof index](../test/README.md#bend-proofs) links each model to its
implementation witnesses. The inventory below follows the substantive
sections of the pinned drafts. A law proves the stated model rule. A Zig or
wire witness exercises the corresponding implementation boundary. The last
column identifies where the evidence stops.

These are contracts over abstract inputs. The [draft handshake](../test/engine/opening_laws/LAWS.bend)
requires a positive message limit and models the conflicting sender and
receiver crypto names independently. Enforcing the peer's limit on outgoing
messages is deferred with the opening record.
Its session transcript orders the two serialized identifier ranks before
hashing. The [crossed hello laws](../test/driver/crossed_hellos_laws/LAWS.bend)
cover the winner and the implementation tie rule. Actual hashes, key
generation, signed bytes and per-connection freshness require executable evidence.

The [handoff book](../test/engine/handoff_laws/LAWS.bend) follows bootstrap
fetch, deposit and withdrawal through both envelopes. It models both
session bindings, signer checks and replay history. The draft accepts an
unused lower count after a higher one. The implemented high-water rule
refuses it. Signature validity is an input to the model. The [transition
plan](planning/ocapn-crypto-version-handshake.md) owns the profile difference.

### CapTP operations

The [draft review](#draft-review) below is the adoption record for all CapTP
sections. This table tracks operation proof coverage and remaining work.

| Operation | Evidence | Remaining boundary |
| --- | --- | --- |
| Start session | [Negotiation laws](../test/engine/negotiation_laws/PROOF.bend) and handshake fixtures | The pinned draft handshake, crypto representations, and crossed-hello tie breaker follow the [transition plan](planning/ocapn-crypto-version-handshake.md). |
| Deliver only and deliver | [Descriptor roles](../test/session/descriptor_laws/LAWS.bend), [delivery results](../test/session/delivery_laws/LAWS.bend), [answer lifetime](../test/session/answer_laws/LAWS.bend), and [next wire cases](../conformance/ocapn-conformance/next_cases.py) | [Forwarding](../test/session/forward_laws/LAWS.bend) assumes admitted events for the owning resolver. Cycles, publication and actual route changes require live checks. |
| Abort | [Abort laws](../test/engine/peer/abort_laws/LAWS.bend), [caller fault checks](../test/driver/session_fault_test.zig), and [wire probe](../conformance/ocapn-conformance/handshake_abort_probe.py) | The laws start at a decoded abort. Resource cleanup and transport closure remain implementation checks. |
| Listen | [Listener laws](../test/engine/listen_laws/LAWS.bend), [sender claim checks](../test/session/resolver_test.zig), and [next wire cases](../conformance/ocapn-conformance/next_cases.py) | The sender model permits one live settling claim and allows a later claim after it ends. It does not establish a lifetime cap on settling subscriptions. |
| GC exports | [Export release vectors](../test/session/gc_export_laws/LAWS.bend), [per-position arithmetic](../test/support/bounded_arithmetic/LAWS.bend), and [GC checks](../test/session/gc_test.zig) | The vectors model positions as opaque. Bootstrap handling, fixed-width overflow, and table authority have Zig witnesses. |
| GC answers | [Answer lifetime](../test/session/answer_laws/LAWS.bend) and [answer notification checks](../test/session/answer_notification_test.zig) | Incarnation and detached settlement have laws. [Batch release](../test/session/answer_batch_laws/LAWS.bend) projects each position separately. Zig checks table mutation and detached rows. |

### Model

| Section | Evidence | Remaining boundary |
| --- | --- | --- |
| Value, Atom, Container | [Equality checks](../test/model/equality_test.zig), [Syrup value views](../test/codec/syrup/view_test.zig) | These exercise implemented kinds. The draft has a wider value domain. |
| Undefined and Null | [Syrup value views](../test/codec/syrup/view_test.zig), [value model decision](decisions/adr/ADR-0005-passable-value-model.md) | Undefined has a wire arm. A distinct Null is unsupported. |
| Boolean and Integer | [Equality checks](../test/model/equality_test.zig), [Syrup values](../test/codec/syrup/argument_test.zig) | [Passage](../test/model/passage_laws/LAWS.bend) preserves distinct constructors and arithmetic rank. Zig owns the fixed-width representation. |
| Float64 | [Float64 laws](../test/model/float64_laws/LAWS.bend), [Syrup values](../test/codec/syrup/argument_test.zig) | Bit extraction, hashing, and concrete wire round trips remain implementation witnesses. |
| String, Symbol, ByteArray | [Leaf laws](../test/codec/syrup/leaf_laws/LAWS.bend), [decoder checks](../test/codec/syrup/decode_test.zig) | The laws assume a parsed kind and length. Text validity and actual byte representation remain implementation checks. |
| List, Struct, Tagged | [Equality checks](../test/model/equality_test.zig), [struct ordering checks](../test/codec/syrup/struct_order_test.zig) | Recursive observation and field permutation laws assume valid values. Zig owns concrete tag and key admission. |
| Reference, Target, Promise | [Descriptor roles](../test/session/descriptor_laws/LAWS.bend), [answer lifetime](../test/session/answer_laws/LAWS.bend), [local promise pipelines](../test/engine/peer/pipeline_local_promise_test.zig) | Passage assumes stable home identities. The forwarding model accounts for occurrences across finite chains. |
| Error | [Abort laws](../test/engine/peer/abort_laws/LAWS.bend) and [caller fault checks](../test/driver/session_fault_test.zig) | The draft requires an error to round-trip as an error. Its contents and equality are unsettled. |
| Pass Invariant, Pass Type Invariant, Pass Invariant Equality | [Equality checks](../test/model/equality_test.zig) and [oracle cases](../test/oracle/README.md) | [Recursive observations](../test/model/passage_laws/LAWS.bend) cover arbitrary finite routes. The codec and live identity mapping need separate checks. |
| JSON Invariants | [Float64 laws](../test/model/float64_laws/LAWS.bend) address one scalar rule | The draft projection includes Null. A full implementation round trip still needs distinct Null. |

### Notation

The abstract spelling serves human readers. The evidence here concerns the
concrete notation used on the wire.

| Section | Evidence | Remaining boundary |
| --- | --- | --- |
| Notation of the Notation | The grammar conventions describe how to read the draft. | The draft also allows ASCII SP, HT, CR, and LF between tokens. [Notation laws](../test/codec/syrup/notation_laws/LAWS.bend) classify token gaps. Actual parser acceptance needs separate checks. |
| Value, Boolean, Integer, Float64 | [Syrup encoding checks](../test/codec/syrup/encode_test.zig), [decoder checks](../test/codec/syrup/decode_test.zig) | The checks exercise concrete markers, widths, and bytes. Abstract decimal syntax and ties-to-even conversion have separate requirements. |
| String, Symbol, ByteArray | [Leaf laws](../test/codec/syrup/leaf_laws/LAWS.bend), [decoder checks](../test/codec/syrup/decode_test.zig) | Header parsing, UTF-8, and the markers that select a kind remain implementation witnesses. |
| Struct, List, Record | [Syrup values](../test/codec/syrup/argument_test.zig), [record checks](../test/codec/syrup/decode_records_test.zig) | The typed OCapN decoder restricts Struct keys and Record labels. The full generic notation admits a wider domain. |

### Locators

| Section | Evidence | Remaining boundary |
| --- | --- | --- |
| Peer locator and sturdyref identity | [Locator identity laws](../test/model/locator_laws/LAWS.bend) and [equality checks](../test/model/equality_test.zig) | The laws compare identities independently of transport and encoding behavior. |
| Peer and sturdyref Syrup serialization, hints | [Syrup encoding checks](../test/codec/syrup/encode_test.zig), [hint decoding checks](../test/codec/syrup/decode_hints_test.zig) | Raw record and hint parsing remain implementation witnesses. The draft specifies a String Swiss number in the record. The decoder reads bytes. |
| Peer and sturdyref URI serialization | [Peer URI laws](../test/model/locator_uri_laws/LAWS.bend), [URI checks](../test/model/uri_test.zig) | The [record round trip](../test/model/locator_laws/LAWS.bend) starts with validated URI components. The authority split has separate laws. Escapes, query components, and profile-specific Swiss encodings have Zig witnesses. |

### Netlayers

| Section | Evidence | Remaining boundary |
| --- | --- | --- |
| Introduction and Properties of a netlayer | [Stream framing](../test/foundation/stream_framing_laws/LAWS.bend), [netlayer checks](../test/net/netlayer_test.zig), and [Noise TCP checks](../test/net/noise_tcp_test.zig) | [Channel traces](../test/net/channel_laws/LAWS.bend) prove FIFO prefixes and participant-only insertion given authenticated sources. Progress assumes enough delivery opportunities. Each provider must establish these premises. |
| Information a netlayer must provide | [Locator identity laws](../test/model/locator_laws/LAWS.bend) and [transport matrix](boundaries.md#transports-and-peer-identity) | Providers own the interpretation and validation of their designators and hints. |
| Tor Onion Netlayer and Implementing the netlayer | [Tor control](../test/net/onion_control_test.zig), [SOCKS](../test/net/onion_socks5_test.zig), and the baseline onion conformance lane | Tor security properties require live evidence. Next-profile onion conformance remains deferred. |

## Draft review

Every top-level section and each of its second-level sections needs a row,
including sections upstream adds. The introduction, document links, history,
funding, and the draft warning are excluded as framing. Heading text inside
fenced examples stays in the fingerprint without creating section boundaries.

The hello and its crypto representations, including identifiers and signed
handoff records that depend on them, stay shared and deferred under
[the transition plan](planning/ocapn-crypto-version-handshake.md). The newer
operation contracts are adopted on next under
[ADR-0065](decisions/adr/ADR-0065-next-profile-operations.md). `1.0`
conversations keep the Goblins-compatible opening and operations, and this
table does not count them as current-draft conformance.

Cross-session promise-call evidence exercises Host forwarding. Custom Node
embeddings must provide the [callable projection](boundaries.md#protocol-and-interop)
that Host installs. The live `goblins-relayed-give` trace checks a queued Goblins
invocation before settlement as well as the redeemed direct call afterward.
The checks establish FIFO calls through the same route,
not stronger ordering between an introducing route and a redeemed direct route.

| Section | Profile | State | Evidence | Decision | Text |
| --- | --- | --- | --- | --- | --- |
| CapTP Overview | both | adopted | `zig build test` | none | d6f70e96056a |
| Establishing a connection | both | deferred | none | `docs/planning/ocapn-crypto-version-handshake.md` | 5d50ab18e82c |
| Sending and receiving messages | next | adopted | `zig build test`, `zig build ocapn-conformance-next` | none | 5b5347710d05 |
| Ending a session | both | adopted | `zig build test` | none | 91c405bb4b4f |
| Promises | both | adopted | `zig build test` | none | 44cfa92a7e5b |
| Promise and Resolver Objects | both | adopted | `zig build test` | none | 6a1de750e0dd |
| Promise pipelining | next | adopted | `zig build test`, `zig build ocapn-conformance-next` | none | b8c4436d2bb0 |
| Cryptography | both | deferred | none | `docs/planning/ocapn-crypto-version-handshake.md` | f155f1b82e8f |
| Public Key | both | deferred | none | `docs/planning/ocapn-crypto-version-handshake.md` | b2d3ae686b1d |
| Public Identifier | both | deferred | none | `docs/planning/ocapn-crypto-version-handshake.md` | 2132ca400439 |
| Session ID | both | deferred | none | `docs/planning/ocapn-crypto-version-handshake.md` | 43ba3f2cb6e6 |
| Signature | both | deferred | none | `docs/planning/ocapn-crypto-version-handshake.md` | 0d8e55d19a90 |
| Third Party Handoffs | both | adopted | `zig build test` | none | 6c28d6157a1b |
| Handoffs from the Gifter's perspective | both | deferred | none | `docs/planning/ocapn-crypto-version-handshake.md` | 726cc09f7bbf |
| Handoffs from the Receiver's perspective | both | deferred | none | `docs/planning/ocapn-crypto-version-handshake.md` | 2b4d5b679dca |
| Handoffs from the Exporter's perspective | both | deferred | none | `docs/planning/ocapn-crypto-version-handshake.md` | 0fbc3eeea350 |
| The bootstrap Object | both | adopted | `zig build test` | none | 3af421cbac01 |
| `fetch` | next | adopted | `zig build test`, `zig build ocapn-conformance-next` | none | 9a0a90077309 |
| `deposit-gift` | next | adopted | `zig build test`, `zig build ocapn-conformance-next` | none | db4d18d75a9b |
| `withdraw-gift` | both | deferred | none | `docs/planning/ocapn-crypto-version-handshake.md` | 2e7533f1c183 |
| Operations | both | adopted | `zig build test` | none | 8b26b571a1c1 |
| `op:start-session` | both | deferred | none | `docs/planning/ocapn-crypto-version-handshake.md` | d7646182420b |
| `op:deliver-only` | next | adopted | `zig build test`, `zig build ocapn-conformance-next` | none | e604032ff445 |
| `op:deliver` | next | adopted | `zig build test`, `zig build ocapn-conformance-next` | none | 470a67a16c59 |
| `op:abort` | both | adopted | `zig build test`, `zig build oracle-check`, `zig build ocapn-conformance`, `test/oracle/corpus/op_abort.bin` | none | 74f1ff26a307 |
| `op:listen` | next | adopted | `zig build test`, `zig build ocapn-conformance-next` | none | d9e2f9da8ea7 |
| `op:gc-exports` | both | adopted | `zig build test`, `zig build oracle-check`, `zig build ocapn-conformance`, `zig build goblins-gc`, `test/oracle/corpus/op_gc_exports.bin` | none | ccb238956fb5 |
| `op:gc-answers` | both | adopted | `zig build test`, `zig build oracle-check`, `zig build ocapn-conformance`, `zig build goblins-gc`, `test/oracle/corpus/op_gc_answers.bin` | none | 1cff19c14cf6 |
| Descriptors | both | adopted | `zig build test` | none | 9724642c9b81 |
| `desc:import-object` | both | adopted | `zig build test`, `zig build ocapn-conformance`, `zig build goblins-interop` | none | bd4c29950636 |
| `desc:import-promise` | both | adopted | `zig build test`, `zig build ocapn-conformance`, `zig build goblins-interop` | none | e7bec9baf689 |
| `desc:export` | both | adopted | `zig build test`, `zig build oracle-check`, `zig build ocapn-conformance`, `zig build goblins-interop` | none | 3774fe4d56d5 |
| `desc:answer` | both | adopted | `zig build test`, `zig build ocapn-conformance`, `zig build goblins-interop` | none | aa0e37267eb1 |
| `desc:sig-envelope` | both | deferred | none | `docs/planning/ocapn-crypto-version-handshake.md` | 96a37a57b972 |
| `desc:handoff-give` | both | deferred | none | `docs/planning/ocapn-crypto-version-handshake.md` | 0243b7dd18c5 |
| `desc:handoff-receive` | both | deferred | none | `docs/planning/ocapn-crypto-version-handshake.md` | ccd6bca5fecb |
| `op:get` | next | adopted | `zig build test`, `zig build ocapn-conformance-next` | none | removed |
| `op:index` | next | adopted | `zig build test`, `zig build ocapn-conformance-next` | none | removed |
| `op:untag` | next | adopted | `zig build test`, `zig build ocapn-conformance-next` | none | removed |

## Upstream suite review

This table covers every Python source in the separately pinned suite: test
modules, shared session setup, message types, and netlayers.
The suite at `31f0b806108a` speaks the four-field opening used by Goblins.
[Upstream watch](upstream-watch.md#session-cryptography-shape) records
why the newer suite and the draft require different opening records.

The baseline TCP runner runs all discovered test modules except
`tests.op_abort`, replaced by the strict portable abort probe. These rows are
execution policy: every pending source blocks the run, a deferred module
reports its decision, and an adopted module must run without skips. The onion
runner has its own exclusions.

`zig build ocapn-conformance-next` first runs the baseline lane, then the
adopted upstream assertions through a next wire fixture and locally written draft
cases ([suite notes](../conformance/ocapn-conformance/README.md)).

| Suite source | Profile | State | Evidence | Decision | Text |
| --- | --- | --- | --- | --- | --- |
| `contrib/__init__.py` | 1.0 | adopted | `zig build ocapn-conformance` | none | 5bc573f9ff1a |
| `contrib/__init__.py` | next | adopted | `zig build ocapn-conformance-next` | none | 5bc573f9ff1a |
| `contrib/syrup.py` | 1.0 | adopted | `zig build ocapn-conformance` | none | 6d61d26e80e0 |
| `contrib/syrup.py` | next | adopted | `zig build ocapn-conformance-next` | none | 6d61d26e80e0 |
| `netlayers/__init__.py` | 1.0 | adopted | `zig build ocapn-conformance` | none | 5bc573f9ff1a |
| `netlayers/__init__.py` | next | adopted | `zig build ocapn-conformance-next` | none | 5bc573f9ff1a |
| `netlayers/base.py` | 1.0 | adopted | `zig build ocapn-conformance` | none | 717f4ba837eb |
| `netlayers/base.py` | next | adopted | `zig build ocapn-conformance-next` | none | 717f4ba837eb |
| `netlayers/onion.py` | 1.0 | adopted | `zig build ocapn-conformance-onion` | none | df3a7bb1b79e |
| `netlayers/onion.py` | next | deferred | none | `conformance/ocapn-conformance/README.md` | df3a7bb1b79e |
| `netlayers/testing_only_tcp.py` | 1.0 | adopted | `zig build ocapn-conformance` | none | 85e9156fef7f |
| `netlayers/testing_only_tcp.py` | next | adopted | `zig build ocapn-conformance-next` | none | 85e9156fef7f |
| `test_runner.py` | 1.0 | adopted | `zig build ocapn-conformance` | none | 735c7c1859c7 |
| `test_runner.py` | next | deferred | none | `conformance/ocapn-conformance/README.md` | 735c7c1859c7 |
| `tests/__init__.py` | 1.0 | adopted | `zig build ocapn-conformance` | none | 5bc573f9ff1a |
| `tests/__init__.py` | next | adopted | `zig build ocapn-conformance-next` | none | 5bc573f9ff1a |
| `tests/op_abort.py` | 1.0 | deferred | none | `conformance/ocapn-conformance/README.md` | 6e3e0b65cb5d |
| `tests/op_abort.py` | next | deferred | none | `conformance/ocapn-conformance/README.md` | 6e3e0b65cb5d |
| `tests/op_deliver.py` | 1.0 | adopted | `zig build ocapn-conformance` | none | 56b1a38c429e |
| `tests/op_deliver.py` | next | adopted | `zig build ocapn-conformance-next` | none | 56b1a38c429e |
| `tests/op_gc.py` | 1.0 | adopted | `zig build ocapn-conformance` | none | e9964a64c977 |
| `tests/op_gc.py` | next | adopted | `zig build ocapn-conformance-next` | none | e9964a64c977 |
| `tests/op_listen.py` | 1.0 | adopted | `zig build ocapn-conformance` | none | 11bd8e93613a |
| `tests/op_listen.py` | next | adopted | `zig build ocapn-conformance-next` | none | 11bd8e93613a |
| `tests/op_start_session.py` | 1.0 | adopted | `zig build ocapn-conformance` | none | ea082c57606d |
| `tests/op_start_session.py` | next | deferred | none | `docs/planning/ocapn-crypto-version-handshake.md` | ea082c57606d |
| `tests/third_party_handoffs.py` | 1.0 | adopted | `zig build ocapn-conformance` | none | 4d0e346e7d32 |
| `tests/third_party_handoffs.py` | next | adopted | `zig build ocapn-conformance-next` | none | 4d0e346e7d32 |
| `utils/__init__.py` | 1.0 | adopted | `zig build ocapn-conformance` | none | 5bc573f9ff1a |
| `utils/__init__.py` | next | adopted | `zig build ocapn-conformance-next` | none | 5bc573f9ff1a |
| `utils/captp.py` | 1.0 | adopted | `zig build ocapn-conformance` | none | ebe62cf2c565 |
| `utils/captp.py` | next | adopted | `zig build ocapn-conformance-next` | none | ebe62cf2c565 |
| `utils/captp_types.py` | 1.0 | adopted | `zig build ocapn-conformance` | none | 84e9c845a99a |
| `utils/captp_types.py` | next | adopted | `zig build ocapn-conformance-next` | none | 84e9c845a99a |
| `utils/netstrings.py` | 1.0 | adopted | `zig build ocapn-conformance` | none | d267731875b3 |
| `utils/netstrings.py` | next | adopted | `zig build ocapn-conformance-next` | none | d267731875b3 |
| `utils/ocapn_uris.py` | 1.0 | adopted | `zig build ocapn-conformance` | none | 3455f8b30867 |
| `utils/ocapn_uris.py` | next | adopted | `zig build ocapn-conformance-next` | none | 3455f8b30867 |
| `utils/test_suite.py` | 1.0 | adopted | `zig build ocapn-conformance` | none | 72a2a5fa4eba |
| `utils/test_suite.py` | next | adopted | `zig build ocapn-conformance-next` | none | 72a2a5fa4eba |
