/* Generated from src/c_abi/host/mod.zig by tools/gen/header/host.zig.
   Do not edit by hand: run `zig build gen-header-host`.
   Function signatures are reflected from the Zig source, so this header
   cannot drift from the implementation.

   The byte-fed host tier's public C ABI: a separate archive
   (libglowcap_host) from libglowcap_ocapn (ADR-0022). It is a
   companion, not a superset: it exports only the glowcap_host_* family and
   shares the value vocabulary (GlowcapFrame, GlowcapManagedFrame,
   GlowcapContext, GlowcapArgument, GlowcapReference, GlowcapLastAbort) and
   the return codes by layout with glowcap_ocapn.h (included below), so a
   consumer links BOTH archives and includes BOTH headers. The family has
   its own last-error slot, read through glowcap_host_last_error rather
   than glowcap_ocapn's glowcap_last_error. */
#ifndef GLOWCAP_HOST_H
#define GLOWCAP_HOST_H

#include <stddef.h>
#include <stdint.h>
#include "glowcap_ocapn.h"

#ifdef __cplusplus
extern "C" {
#endif
/* A GlowcapHost is the multi-session CapTP host for an embedder that
   owns its own loop, sockets, and entropy (ADR-0022). The library owns every
   decision (routing, three-party redeem, gift origination). The embedder
   moves transport packets: feed inbound packets with glowcap_host_session_feed_packet,
   write what glowcap_host_session_take_packet drains, and honor the action queue.
   examples/c/host_embedder_pump.c is a complete embedder built from exactly
   these calls, and the host section of docs/consuming-from-c.md is the
   guided route; read one before wiring the action queue below.

   A vow is this tier's observation handle for the eventual result of a
   send. It is distinct from the passable OCapN promise reference and the
   CapTP answer position that names a session slot. A session_send /
   session_fetch returns a vow; you pipeline more sends against it
   (vow_send / vow_get / …) before it settles, and its outcome
   arrives later as a SETTLE or FAIL action naming that vow's ticket.

   THE ONE LOOP RULE. After any top-level glowcap_host_* call returns OK,
   drain glowcap_host_next_action until GLOWCAP_ERR_WOULD_BLOCK, honoring each
   action. DIAL: borrow the pending view with
   glowcap_host_pending_dial(ticket, route_index), open your own channel from it,
   mint the session with glowcap_host_session_open_pending_dial(ticket, route_index), drive
   its session open, then report glowcap_host_dialed (or
   glowcap_host_dial_failed); FLUSH: drain
   that session's transport output until WOULD_BLOCK and write it;
   NEED_GIFT_ID: draw 32 random bytes and call glowcap_host_provide_gift_id,
   or call glowcap_host_gift_id_failed when entropy cannot be provided;
   SETTLE / FAIL: route the outcome to whatever awaits the vow the action's
   ticket names. Nothing in the library enforces the drain. Honoring it is
   the embedder's side of the contract, and an ignored action strands the
   dial, flush, handoff, or settlement it carries.

   THREADING AND REENTRANCY. One thread (or one green-thread scheduler)
   drives one host; nothing locks. The one callback (a behavior answering
   a deliver) fires on the thread executing the enclosing glowcap_host_*
   call. Any verb that sends, opens, settles, feeds, drains, releases or
   closes may run queued work before it returns, behaviors included, so
   hold no lock across one that a behavior also takes. take_outbound and
   the readers run none. Inside a behavior the enqueueing verbs are legal
   (among them
   session_send/session_tell, session_listen, session_resolve,
   vow_send/vow_index/vow_untag/vow_get, the turn verbs (with the callback's own turn),
   ref_release, session_set_exporter_location, session_is_open, the error
   readers) and their effects encode and pump when the enclosing call
   unwinds. The host-driving verbs (among them feed, take_outbound,
   next_action, pump_drain, the dial reports, open_*, publish/spawn,
   fetch/enliven, close and release) are refused there with
   GLOWCAP_ERR_INVALID_ARGUMENT. A verb reaching the host from a thread
   other than the one driving it is refused the same way before it touches
   host state, with glowcap_host_last_error naming WrongThread; two calls
   racing each other are still a data race.

   WHEN A SESSION HAS ENDED. A session ends when it refuses a frame, when its
   partner aborts, when it is cancelled, when its FINISH runs to its end, or
   when the Host ends it. Its glowcap_host_session_lifecycle_state is
   TERMINATING, then CLOSED once you have taken the one CLOSE action that names
   it. That CLOSE and a feed refused with GLOWCAP_ERR_CLOSED ask for the same
   steps, whichever you meet first:

   1. Drop the input you hold for it. No feed or resume takes any.
   2. Take and write the output it still has queued: the last frames of a
      FINISH, or an op:abort. Reporting before that loses them.
   3. Call glowcap_host_session_transport_closed with how the transport ended:
      ENDED, READ_FAILED or WRITE_FAILED when it did, and ABANDONED when you
      are the one closing it.
   4. Release the session.

   WHAT A REFUSED FEED MEANS. Every feed call answers in the same terms:

   - GLOWCAP_ERR_WOULD_BLOCK: the session has too much output queued, and the
     call took nothing. Drain actions, write the output, and feed the same
     bytes again before any behind them.
   - GLOWCAP_ERR_INTERNAL with no glowcap_host_session_last_abort: no memory,
     and the call took nothing. Wait GLOWCAP_HOST_MEMORY_RETRY_MS and feed the
     same bytes again before any behind them.
   - GLOWCAP_ERR_INVALID_ARGUMENT or GLOWCAP_ERR_NULL_POINTER: the call was
     misplaced or malformed, and took nothing.
   - GLOWCAP_ERR_CLOSED: the session has ended. Either it had ended before the
     call, which then changes nothing it reports, or its sealed channel refused
     these bytes, which glowcap_host_session_last_abort names.
   - Any other failure: these bytes ended the session, and
     glowcap_host_session_last_abort names why.

   A feed can also succeed and leave its session ended, over input it took and
   could not serve. The CLOSE says so. */

/* A byte-fed multi-session CapTP host: one identity, one routing and
   redeem authority, many sessions. Created by glowcap_host_new /
   glowcap_host_new_in; released by glowcap_host_release, always after its
   sessions. */
typedef struct GlowcapHost GlowcapHost;

/* One byte-fed CapTP session a host minted. Released by
   glowcap_host_session_release, always before the host. */
typedef struct GlowcapHostSession GlowcapHostSession;

/* The current turn, passed to a behavior callback so it can forward and
   eventual-send while handling a deliver (glowcap_host_turn_*). Valid only
   for the duration of that callback: stashing the pointer and using it
   after the callback returns is undefined behavior. */
typedef struct GlowcapHostTurn GlowcapHostTurn;

/* A hosted object's behavior, invoked on each deliver. verb/args are
   borrowed for the call; each GlowcapReference leaf is nevertheless
   one application retain and must eventually be returned with
   glowcap_host_ref_release. Copying its { id } bytes does not create
   another retain. The vat reads *out_reply's payload after you
   return: before the library call that ran this callback returns,
   and before any behavior callback is entered again. Keep its bytes
   valid and unchanged until whichever comes first (point them at
   your ctx or a buffer you own, not a callback stack local). Any
   non-OK return settles the answer broken with a generic reason. A
   tell has no answer, so its failure becomes one "tell.behavior"
   record in the Context the Host was made in, which
   glowcap_context_next_failure reads. Its result is the code you
   returned, or GLOWCAP_ERR_INTERNAL for OK after
   glowcap_host_turn_break and for a number that is no GLOWCAP_ERR_*
   code. The partner is told nothing. A tell queued on a promise
   that then breaks or settles to data reaches no behavior, and
   leaves the same record with the name and result a tell to that
   promise is then refused with. A NULL verb means no leading
   selector. A non-NULL verb of length zero is the empty-symbol
   selector. */
typedef int32_t (*GlowcapHostBehavior)(void *ctx, GlowcapHostTurn *turn,
    const uint8_t *verb, size_t verb_len, const GlowcapArgument *args,
    size_t args_len, GlowcapArgument *out_reply);

/* Release a hosted object's ctx when the object is torn down. NULL to keep
   ctx. Runs exactly once per registration that took ownership; must call
   no glowcap_host_* function. */
typedef void (*GlowcapHostCtxFree)(void *ctx);
#define GLOWCAP_TRACE_SESSION_OPEN 0
#define GLOWCAP_TRACE_MESSAGE 1
#define GLOWCAP_TRACE_SESSION_CLOSE 2
#define GLOWCAP_TRACE_DIGEST_BYTES 16

/* One live-trace fact (glowcap_host_set_trace). kind selects the live
   fields; string views are borrowed for the callback only. SESSION_OPEN
   carries session, partner, verified, and the negotiated GLOWCAP_CODEC_*,
   using GLOWCAP_CODEC_UNKNOWN only when this C ABI cannot name it;
   MESSAGE carries session, outbound, and the deliver's verb;
   SESSION_CLOSE carries session. Unused fields are zeroed. */
typedef struct GlowcapTraceEvent {
    /* A GLOWCAP_TRACE_* value. */
    uint32_t kind;
    /* The session the fact is about, stable for the session's life. */
    uint64_t session;
    /* MESSAGE: nonzero when the message left this host. */
    uint8_t outbound;
    /* SESSION_OPEN: whether the realized channel proved the partner's durable name, as a GLOWCAP_DURABLE_PROVENANCE_* value. */
    uint32_t provenance;
    /* SESSION_OPEN: the negotiated GLOWCAP_CODEC_*, or GLOWCAP_CODEC_UNKNOWN when this C ABI cannot name it. */
    uint32_t codec;
    /* SESSION_OPEN: the negotiated GLOWCAP_CAPTP_* profile. */
    uint32_t captp_version;
    /* SESSION_OPEN: the partner's OCapN Designator (dialed, or claimed by its hello). Borrowed. Half a name on its own: OCapN requires a designator and a transport together to tell two locations apart. */
    const uint8_t *designator;
    /* Length of designator. */
    size_t designator_len;
    /* SESSION_OPEN: the locator's OCapN Transport, the netlayer symbol this session runs over (tcp, clear-keyed-tcp, clear-keyed-relay, iroh, webrtc, inproc). Borrowed. */
    const uint8_t *transport;
    /* Length of transport. */
    size_t transport_len;
    /* SESSION_OPEN: the OCapN Session ID, 64 lowercase hex digits, which BOTH peers of this session derive to the same value; empty when the partner sent no session key. Borrowed. Not session above, which is this host's own handle and means nothing to anyone else. */
    const uint8_t *session_id;
    /* Length of session_id. */
    size_t session_id_len;
    /* MESSAGE: the deliver's selector. Borrowed. NULL means absent. Non-NULL with length zero means the empty symbol. */
    const uint8_t *verb;
    /* Length of verb. */
    size_t verb_len;
    /* MESSAGE: the message's wire frame, borrowed; both directions carry it (the fact sites sit at the wire boundary). */
    const uint8_t *frame;
    /* Length of frame, as readable here. */
    size_t frame_len;
    /* MESSAGE: how long the frame really was; equal to frame_len on the callback path, larger when a queued record clipped it to its payload window. */
    size_t frame_total_len;
    /* Records the host dropped between the previous record and this one; always zero on the callback path. */
    uint64_t dropped;
    /* MESSAGE: a tag over the frame's bytes, naming this one message across the two peers that carried it, so a consumer merging two observers of one session folds their sightings into one. Zero on the other kinds. */
    uint8_t digest[16];
} GlowcapTraceEvent;
/* The trace callback: called synchronously at the fact site, on the host's
   one thread, with event and its views borrowed for the call. Must call no
   host-driving verb; stamp, copy, and return. */
typedef void (*GlowcapTraceCallback)(void *ctx, const GlowcapTraceEvent *event);

/* GlowcapHostAction.kind: dial the exporter named by ticket (borrow the pending view with glowcap_host_pending_dial), then report glowcap_host_dialed / glowcap_host_dial_failed. */
#define GLOWCAP_HOST_ACTION_DIAL 0
/* GlowcapHostAction.kind: drain the session's transport-ready output until WOULD_BLOCK and write it. */
#define GLOWCAP_HOST_ACTION_FLUSH 1
/* GlowcapHostAction.kind: draw 32 random bytes and feed them to glowcap_host_provide_gift_id with the ticket, or report failure through glowcap_host_gift_id_failed. */
#define GLOWCAP_HOST_ACTION_NEED_GIFT_ID 2
/* GlowcapHostAction.kind: the vow named by ticket settled fulfilled with value; route the outcome to whatever awaits it. */
#define GLOWCAP_HOST_ACTION_SETTLE 3
/* GlowcapHostAction.kind: the vow named by ticket failed with result and message; route the outcome to whatever awaits it. */
#define GLOWCAP_HOST_ACTION_FAIL 4
/* GlowcapHostAction.kind: the host retired this session; write any queued terminal frame, close its transport, and release the session. */
#define GLOWCAP_HOST_ACTION_CLOSE 5
/* GlowcapHostAction.kind: run the actions taken and yield to the scheduler before draining again. No payload. */
#define GLOWCAP_HOST_ACTION_RESUME 6
/* GlowcapHostAction.kind: interrupt and join the external dial named by ticket, then report glowcap_host_dial_cancelled. */
#define GLOWCAP_HOST_ACTION_CANCEL_DIAL 7
/* Exact partner fetch-refusal text for an unknown publication. Match only with partner origin, application reason, and fetch context. Local misses carry publication_absent. */
#define GLOWCAP_UNKNOWN_SWISSNUM_MESSAGE "unknown swissnum"
/* glowcap_host_close pending policy: seal admission, cancel admitted work, and begin terminal session shutdown. */
#define GLOWCAP_PENDING_CANCEL 0
/* glowcap_host_close pending policy: seal admission and keep driving admitted work before terminal session shutdown. */
#define GLOWCAP_PENDING_FINISH 1
/* GlowcapCloseOptions.abi_version. */
#define GLOWCAP_CLOSE_OPTIONS_ABI_VERSION 1
/* Largest finite GlowcapCloseOptions.grace_ms value. */
#define GLOWCAP_CLOSE_MAX_GRACE_MS 4294967295
/* GlowcapCloseOptions.grace_mode: no grace argument was supplied. */
#define GLOWCAP_CLOSE_GRACE_UNSPECIFIED 0
/* GlowcapCloseOptions.grace_mode: grace_ms is a finite budget. */
#define GLOWCAP_CLOSE_GRACE_FINITE 1
/* GlowcapCloseOptions.grace_mode: finish has no deadline. */
#define GLOWCAP_CLOSE_GRACE_UNBOUNDED 2
/* GlowcapSessionLimitOptions.abi_version. */
#define GLOWCAP_SESSION_LIMIT_OPTIONS_ABI_VERSION 1
/* The owner still admits application work. */
#define GLOWCAP_LIFECYCLE_ACTIVE 0
/* Admission is sealed while admitted work runs. */
#define GLOWCAP_LIFECYCLE_FINISHING 1
/* Terminal resource shutdown is in progress. */
#define GLOWCAP_LIFECYCLE_TERMINATING 2
/* The owner's execution state has reached its close barrier. */
#define GLOWCAP_LIFECYCLE_CLOSED 3
/* glowcap_host_session_transport_closed transport_end: the partner ended its stream. The Host sees whether it stopped inside a frame. */
#define GLOWCAP_TRANSPORT_ENDED 0
/* transport_end: a read failed. */
#define GLOWCAP_TRANSPORT_READ_FAILED 1
/* transport_end: a write failed. */
#define GLOWCAP_TRANSPORT_WRITE_FAILED 2
/* transport_end: the caller let go of a transport that had not failed, which abandons what the session still held, except the output a FINISH promised. */
#define GLOWCAP_TRANSPORT_ABANDONED 3
/* glowcap_host_session_transport_closed out_outcome: the session ended with no failure. */
#define GLOWCAP_SESSION_END_CLEAN 0
/* out_outcome: the caller's transport error is the session's. */
#define GLOWCAP_SESSION_END_TRANSPORT 1
/* out_outcome: the caller's transport error is the session's, and the discard last_abort names is its consequence. */
#define GLOWCAP_SESSION_END_TRANSPORT_DISCARDED 2
/* out_outcome: last_abort names the session's error, and a transport error is its consequence. */
#define GLOWCAP_SESSION_END_SESSION 3
/* Default maximum admissible frame for glowcap_host_new / glowcap_host_new_in (bytes): mirrors session.SessionLimits.max_frame_bytes. */
#define GLOWCAP_DEFAULT_FRAME_CAP 1048576
/* Bound on one turn's synchronous local Forward chase (caretaker over attenuator). Hop N+1 breaks the answer instead of spinning. */
#define GLOWCAP_MAX_LOCAL_FORWARD_HOPS 256
/* Discovery-posture dial retry interval in milliseconds, projected from the shared driver_core default. */
#define GLOWCAP_DISCOVERY_DIAL_RETRY_MS 3000
/* Discovery-posture dial attempt budget, including the first attempt. */
#define GLOWCAP_DISCOVERY_DIAL_MAX_ATTEMPTS 24
/* Milliseconds a session has to close once its partner ends its stream or the session itself ends. The work the Host still owes the partner and the partner's reading of the final frames share it, and then whoever drives the Host ends the transport. */
#define GLOWCAP_HOST_TRANSPORT_CLOSE_MS 5000
/* Milliseconds between two tries of a drain that ran out of memory, before feeding bytes refused for memory again, and between offers of input a limited Host holds. The interval is fixed. glowcap_host_next_action states the whole retry rule, which the driver loop and a caller of the byte-fed Host both follow. */
#define GLOWCAP_HOST_MEMORY_RETRY_MS 250
/* GlowcapPartnerIdentity.provenance: a lower layer proved the partner holds the durable key it claims, and that key names the far end of the byte channel this session runs over, so the partner and the endpoint this session is encrypted to are one node. */
#define GLOWCAP_DURABLE_PROVENANCE_AUTHENTICATED_TRANSPORT 0
/* GlowcapPartnerIdentity.provenance: nothing proved the name. A partner that claimed no durable identity at all lands here too, having no identity to have authenticated. */
#define GLOWCAP_DURABLE_PROVENANCE_UNAUTHENTICATED 1

typedef struct GlowcapCloseOptions {
    /* GLOWCAP_CLOSE_OPTIONS_ABI_VERSION. */
    uint32_t abi_version;
    /* sizeof(GlowcapCloseOptions). */
    size_t struct_size;
    /* GLOWCAP_PENDING_CANCEL or GLOWCAP_PENDING_FINISH. */
    uint32_t pending;
    /* GLOWCAP_CLOSE_GRACE_*; CANCEL requires UNSPECIFIED. */
    uint32_t grace_mode;
    /* Finite finish grace in milliseconds; CANCEL requires zero. */
    uint32_t grace_ms;
} GlowcapCloseOptions;

typedef struct GlowcapSessionLimitOptions {
    /* GLOWCAP_SESSION_LIMIT_OPTIONS_ABI_VERSION. */
    uint32_t abi_version;
    /* sizeof(GlowcapSessionLimitOptions). */
    size_t struct_size;
    /* Maximum inbound frame bytes; zero leaves the current value unchanged. */
    size_t max_frame_bytes;
    /* Maximum queued calls per pending answer; zero leaves the current value unchanged. */
    size_t queue_cap;
    /* Transient outbound byte waterline; zero leaves the current value unchanged. */
    size_t outbound_high_water_bytes;
    /* Durable sent-answer bytes retained after transient flow accounting; zero leaves the current value unchanged and values above UINT32_MAX are refused. */
    size_t max_retained_sent_answer_bytes;
    /* Host-wide cap on live sessions; zero leaves the current value unchanged. */
    size_t max_sessions;
} GlowcapSessionLimitOptions;

/* One embedder effect popped from glowcap_host_next_action. kind selects the
   live fields: DIAL carries ticket and route_index (borrow the pending view with
   glowcap_host_pending_dial). DIAL and CANCEL_DIAL also carry route_index.
   FLUSH and CLOSE carry session;
   NEED_GIFT_ID carries ticket. SETTLE carries the settled vow id in ticket
   and the fulfilled value in value; FAIL carries the vow id in ticket and
   the typed failure code in result and the reason in message/message_len.
   RESUME ends the batch and carries no payload. Run the actions
   already taken and yield to the scheduler before draining again.
   After RESUME the next memory clock reading starts one final retry
   interval for a sealed writer before a pressure close.
   Every popped byte view and
   value's sub-structure are host-owned and valid until the NEXT
   glowcap_host_next_action call, which frees them. Unused fields are zeroed. */
typedef struct GlowcapHostAction {
    /* A GLOWCAP_HOST_ACTION_* value. */
    uint32_t kind;
    /* DIAL: the report-back handle; SETTLE/FAIL: the vow that settled. */
    uint64_t ticket;
    /* DIAL/CANCEL_DIAL: the concrete route within ticket's logical dial; zero otherwise. */
    size_t route_index;
    /* FLUSH/CLOSE: the session to drain or condemn; NULL otherwise. */
    GlowcapHostSession *session;
    /* SETTLE: the fulfilled value; zeroed otherwise. */
    GlowcapArgument value;
    /* FAIL: the break reason; NULL otherwise. */
    const uint8_t *message;
    size_t message_len;
    /* CLOSE: GLOWCAP_OK or GLOWCAP_ERR_TIMEOUT. FAIL: GLOWCAP_ERR_BROKEN or GLOWCAP_ERR_CLOSED; zero otherwise. */
    int32_t result;
    /* FAIL: failure provenance, reason and operation context. Zero fields otherwise. */
    GlowcapBreakCause cause;
} GlowcapHostAction;

/* One shared arm callback for GlowcapHostPumpHooks (flush, close,
   need_gift_id, complete for SETTLE/FAIL, dial). Return GLOWCAP_OK or a
   real GLOWCAP_ERR_*. When out_progressed is non-NULL, set it to 1 if the
   arm counts as quiescence progress; leave 0 for a handled notice a
   sibling shuttle already covers. action views are host-owned until the
   next glowcap_host_next_action (glowcap_host_pump_drain pops internally). */
typedef int32_t (*GlowcapHostPumpArmFn)(void *ctx, GlowcapHost *host,
    const GlowcapHostAction *action, uint32_t *out_progressed);
/* Opt-in embedder hooks for glowcap_host_pump_drain (ADR-0022).
   NULL arm pointers skip that kind (no error, no progress).
   The pull-queue remains normative. This is a convenience wrapper's
   callback surface, not a replacement for glowcap_host_next_action. */
typedef struct GlowcapHostPumpHooks {
    /* Caller context passed to every arm. */
    void *ctx;
    /* FLUSH arm, or NULL to skip. */
    GlowcapHostPumpArmFn flush;
    /* CLOSE arm, or NULL to skip. */
    GlowcapHostPumpArmFn close;
    /* NEED_GIFT_ID arm, or NULL to skip. */
    GlowcapHostPumpArmFn need_gift_id;
    /* SETTLE and FAIL arm, or NULL to skip. */
    GlowcapHostPumpArmFn complete;
    /* DIAL arm, or NULL to skip. */
    GlowcapHostPumpArmFn dial;
} GlowcapHostPumpHooks;

/* Read the exact reflected callable and layout identity of this Host archive. */
uint64_t glowcap_host_archive_fingerprint(void);
/* Create a byte-fed host bound to a caller-drawn 64-byte seed buffer (the host
   never draws entropy), allocating through the library allocator.

   seed_len must be 64. The first 32 bytes are the durable identity and must
   stay stable across restarts, because a keyed locator's designator derives
   from them. The next 32 are the session-key root, and they must be FRESH PER
   PROCESS: they are what makes each CapTP session sign with its own key, so an
   old handoff certificate cannot resolve against a session opened after a
   restart. A durable-only 32-byte seed is refused. CapTP session keys must not
   silently reuse the identity seed (ADR-0028).

   The host copies both halves, and it replaces its root as it opens each
   session, so it never holds what derived an earlier session's key. Wipe your
   copy of the root when this call returns.

   frame_cap sizes every session's maximum admissible frame; a
   nonzero verify_partner keeps partner-signature verification on (the secure
   default); codec is GLOWCAP_CODEC_SYRUP or GLOWCAP_CODEC_CAPNP.
   GLOWCAP_CODEC_UNKNOWN is an output sentinel and is refused here.
   captp_version is the GLOWCAP_CAPTP_* profile this host prefers, and features is
   the GLOWCAP_FEATURE_* bitmask this host offers. The signed hello carries those
   preferences as locator hints; each session settles version and codec with its
   partner, falling back to v1.0/Syrup when needed, and runs only the intersection
   of the two offered feature sets. An absent feature hint means the baseline set,
   which excludes GLOWCAP_FEATURE_UNTAG because Goblins does not implement it.
   GLOWCAP_CAPTP_V1_0 with GLOWCAP_CODEC_SYRUP remains the interop floor; callers
   may pass GLOWCAP_FEATURE_FULL on that same wire version, and the hello and
   settled session use only the v1.0-eligible subset.
   local_turn_budget caps local-turn amplification per session (ADR-0018):
   GLOWCAP_LOCAL_TURN_BUDGET_DEFAULT applies the Zig Host's finite default,
   GLOWCAP_LOCAL_TURN_BUDGET_UNBOUNDED turns the cap off, and any other value
   is the cap.
   release_on_drop is the Host-wide setting a binding reads when it projects a
   far capability (ADR-0025): nonzero means the capability releases its Host
   retain when the language's scope end for it is observed. A binding whose
   release rides a finalizer passes 0 and keeps its per-session opt-in. Read it
   with glowcap_host_release_on_drop and change it with
   glowcap_host_set_release_on_drop. The Host attaches no behavior to it.
   *out_host receives the handle; release with glowcap_host_release. */
int32_t glowcap_host_new(const uint8_t *seed, size_t seed_len, size_t frame_cap, uint32_t verify_partner, uint32_t codec, uint32_t captp_version, uint32_t features, uint32_t local_turn_budget, uint32_t release_on_drop, GlowcapHost **out_host);
/* glowcap_host_new allocating every byte the host owns through context's host
   allocator (glowcap_context_new_with_allocator). */
int32_t glowcap_host_new_in(GlowcapContext *context, const uint8_t *seed, size_t seed_len, size_t frame_cap, uint32_t verify_partner, uint32_t codec, uint32_t captp_version, uint32_t features, uint32_t local_turn_budget, uint32_t release_on_drop, GlowcapHost **out_host);
/* Read the Host-wide release-on-drop setting (ADR-0025) into *out_enabled as 0 or 1. */
int32_t glowcap_host_release_on_drop(GlowcapHost *host, uint32_t *out_enabled);
/* Set the Host-wide release-on-drop setting (ADR-0025) for capabilities the
   Host projects after this call: nonzero turns it on. A binding whose release
   rides a finalizer leaves it off and keeps its per-session opt-in. */
int32_t glowcap_host_set_release_on_drop(GlowcapHost *host, uint32_t enabled);
/* Return the Host's stable identity in its owning Context's diagnostic namespace. The context-less convenience constructor reports zero because it has no Context diagnostic namespace to allocate from. */
int32_t glowcap_host_diagnostic_id(GlowcapHost *host, uint64_t *out_id);
/* Seal application admission and begin or escalate terminal Host close. now_ms is
   a reading from the embedder's monotonic millisecond clock. FINISH keeps
   already-admitted work running under its finite or explicitly unbounded grace.
   Repeated calls share the first deadline: CANCEL may escalate FINISH and FINISH
   never weakens or restarts an existing barrier. This closes without releasing
   the Host handle. */
int32_t glowcap_host_close(GlowcapHost *host, const GlowcapCloseOptions *options, int64_t now_ms);
/* Apply the current monotonic clock reading to a started close and write its
   GLOWCAP_LIFECYCLE_* state. Expired FINISH escalates through the shared CANCEL
   path. After teardown reaches CLOSED, a finite grace expiry returns
   GLOWCAP_ERR_TIMEOUT together with CLOSED. */
int32_t glowcap_host_close_progress(GlowcapHost *host, int64_t now_ms, uint32_t *out_state);
/* The longest a close driver may wait for new input before calling
   glowcap_host_close_progress again: milliseconds until the nearest FINISH grace
   deadline (the Host's own or any session's), clamped at zero. Writes -1 when no
   finite deadline is pending; only feed, action-drain, settle, or escalation
   activity can then advance terminal progress, so the embedder may park on
   activity alone. The value drops straight into a wait primitive's timeout
   argument. */
int32_t glowcap_host_close_wait_ms(GlowcapHost *host, int64_t now_ms, int64_t *out_wait_ms);
/* Observe the current GLOWCAP_LIFECYCLE_* state without advancing time. The
   ordinary byte-feed and action-drain cycle advances terminal work; call
   glowcap_host_close_progress when the embedder clock advances. CLOSED means every
   session and queued Host effect has retired. A prior finite grace expiry returns
   GLOWCAP_ERR_TIMEOUT together with CLOSED. */
int32_t glowcap_host_lifecycle_state(GlowcapHost *host, uint32_t *out_state);
/* Release the host and everything it owns: every still-open session (each
   still-parked vow breaks inside this call, its undrained completion freed
   with the rest of the action queue), the vow map, parked actions, the node,
   and the publication rows (each publication's free runs exactly once here). NULL is
   a no-op. Session (GlowcapHostSession) handles this host minted are freed with it.
   Never touch one after its host is gone. Because release is terminal, an embedder
   may transfer exclusive ownership to a finalizer thread after every Host call has
   returned; no live Host verb gains cross-thread permission. Refusal from inside a
   callback or a glowcap_host_pump_drain hook sets last error and leaves the handle
   live. A teardown failure also sets
   last error but consumes the handle after completing the ownership sweep.
   Release result: negative retains ownership, zero consumes successfully, and
   positive consumes with a failure. Use glowcap_release_result_consumed and
   glowcap_release_result_code before retrying or reporting the failure. */
int32_t glowcap_host_release(GlowcapHost *host);
/* Return the byte length of the host key prefix of a valid durable designator for a built-in transport, or zero if none. This pure projection does not authenticate the key. */
size_t glowcap_host_designator_key_len(const uint8_t *transport, size_t transport_len, const uint8_t *designator, size_t designator_len);
/* Derive the canonical key designator (exactly 64 lowercase hex digits) from a
   32-byte Ed25519 durable identity seed, the public half of the first half of
   the 64-byte buffer glowcap_host_new takes. CapTP session signing keys come
   from the second half (ADR-0028), not from this designator seed. Writes 64
   bytes into out (out_len must be at least 64). Used by a clear-keyed-tcp listener
   whose locator designator is this durable identity (ADR-0028). */
int32_t glowcap_host_designator_from_seed(const uint8_t *seed, size_t seed_len, uint8_t *out, size_t out_len);
/* Derive the sealed designator (exactly 128 lowercase hex digits) from the same
   32-byte seed: the 64 digits glowcap_host_designator_from_seed writes, then the
   fingerprint of the ML-DSA-87 key derived from that seed (ADR-0082). Writes 128
   bytes into out (out_len must be at least 128). A noise-tcp or noise-relay
   locator names a Host by this designator. Each call derives the ML-DSA-87 key
   again in memory it allocates and frees, so a caller keeps the result. */
int32_t glowcap_host_sealed_designator_from_seed(const uint8_t *seed, size_t seed_len, uint8_t *out, size_t out_len);
/* Retain and select this host's complete acceptable location. The Host validates and deep-copies the borrowed locator view. Later dialed and accepted sessions sign this selection regardless of the transport carrying them. */
int32_t glowcap_host_set_advertised_locator(GlowcapHost *host, const GlowcapLocatorView *locator);
/* Retain a dial fallback for transport unless one already exists. It becomes the
   acceptable location only when the Host has no selection; it never displaces a
   route selected for another transport. Key-designator transports use this Host's
   public key; address transports use the unreachable-client placeholder. A
   reachable adapter must publish its complete locator explicitly. */
int32_t glowcap_host_ensure_advertised_locator(GlowcapHost *host, const uint8_t *transport, size_t transport_len);
/* Remove the retained locator for transport. Removing the selected route leaves
   no acceptable location until one is set or ensured; another retained route is
   never chosen implicitly. Existing sessions retain the signed hello snapshot
   they already sent. */
int32_t glowcap_host_remove_advertised_locator(GlowcapHost *host, const uint8_t *transport, size_t transport_len);
/* Apply versioned selective session-limit overrides before minting sessions.
   Zero fields leave the current value unchanged. Already-open peers keep the
   limits they were minted with. A frame limit larger than the Host's memory
   limit keeps room for is refused GLOWCAP_ERR_INVALID_ARGUMENT, so raise the
   memory limit first. `options` is borrowed and must not be NULL. */
int32_t glowcap_host_set_session_limits(GlowcapHost *host, const GlowcapSessionLimitOptions *options);
/* Limit the memory this Host allocates to limit_bytes. Zero removes the limit.
   The Host keeps room below the limit for work that frees memory, sized by its
   frame cap, so a limit too small for that room returns
   GLOWCAP_ERR_INVALID_ARGUMENT, and so does one below what the Host holds now.
   Either refusal names the least limit the Host takes in last_error, and a
   refused call changes nothing.

   A Host near its limit holds each frame that starts work for a partner, unless
   its session is under its floor (glowcap_host_set_memory_session_floor). The
   feed returns GLOWCAP_ERR_INTERNAL with no last-abort and takes nothing: wait
   GLOWCAP_HOST_MEMORY_RETRY_MS and feed the same bytes again. A partner's
   releases and abort may use the reserve. Even these can wait for enough
   space to open a sealed record. Answers to calls this Host made may use
   the space below the reserve. Frames stay in order, so a frame behind a
   held call waits with it.
   Work that would pass the limit fails as it does when the allocator has no
   memory.

   Input the Host holds itself waits. An action drain hands out its FLUSH again
   once there is room, and each GLOWCAP_HOST_MEMORY_RETRY_MS on the clock
   glowcap_host_memory_progress is given while there is not.

   When memory patience expires for input or for a sealed write, the Host
   chooses one session to close by memory held, stalled output and pending
   work. That can be another session.
   The Host reports OutOfMemory on the ended session. Release it on CLOSE
   so the Host can recover its memory before ending another session.
   A byte-fed embedder must call glowcap_host_memory_progress to run this clock.

   The count covers protocol state, sessions and the runtime buffers a driver
   loop allocates through the Host. It excludes the Host handle, C wrapper
   storage, behavior and trace storage on the C side, and frames handed to
   the caller. Call from the thread that drives the Host, including when a
   driver loop has taken the Host. */
int32_t glowcap_host_set_memory_limit(GlowcapHost *host, uint64_t limit_bytes);
/* Read into *out_bytes the bytes that percent hundredths of this machine's
   memory is. On Linux a control group limit smaller than the machine counts in
   its place, so a container reads its own limit. Pass the result to
   glowcap_host_set_memory_limit once, when the Host starts: the limit stays a
   byte count and does not follow a later change. A store's record cache and
   what the embedder allocates are outside a Host's count, so choose a share
   that leaves them room. A WebAssembly module reads its address space, the most
   its memory grows to. A percent outside 1 to 100 returns
   GLOWCAP_ERR_INVALID_ARGUMENT, and GLOWCAP_ERR_NOT_FOUND means this system
   does not say how much memory it allows. It needs no Host. */
int32_t glowcap_host_machine_memory_share(uint32_t percent, uint64_t *out_bytes);
/* Set how long input or a sealed write may wait for memory before the Host
   can close one session. The default in milliseconds is
   GLOWCAP_HOST_TRANSPORT_CLOSE_MS. Zero returns GLOWCAP_ERR_INVALID_ARGUMENT.

   The new patience applies to current waits. A byte-fed embedder calls
   glowcap_host_memory_progress after changing it. A driver loop does that
   for the Host it has taken. */
int32_t glowcap_host_set_memory_patience(GlowcapHost *host, uint32_t patience_ms);
/* Set how many bytes a session may hold and still have its new calls read while
   the Host refuses new work for memory. Such a call is read when it and a reply
   as large as a frame fit below the room the Host keeps for work that frees
   memory, so one session that fills the Host does not make a quiet one wait.
   Input a session has waiting does not count as held. The default of zero gives
   no session that room.

   Input the Host holds is offered again at the next action drain. The floor
   applies only under a memory limit. A Host a driver loop has taken sets it the
   same way. */
int32_t glowcap_host_set_memory_session_floor(GlowcapHost *host, uint32_t floor_bytes);
/* Give the Host the embedder's monotonic time. *out_wait_ms receives the
   delay until the next call, -1 when nothing waits and zero when an action
   drain is due now. Call after each drain, after changing memory patience,
   and when a feed, resume or outbound take waits for memory. Call again
   within the returned delay even without input.

   Once a retry takes the bytes, waiting for the rest of a frame costs no
   patience. A sealed write waits separately for its own buffer.
   A new wait joins the next round,
   so it may last up to twice the patience. Before ending a session the Host
   retries the work it holds. If the old waits clear, no session needs to end.

   A driver loop makes this call for a Host it has taken. Calling it directly
   on that Host returns GLOWCAP_ERR_INVALID_ARGUMENT. */
int32_t glowcap_host_memory_progress(GlowcapHost *host, int64_t now_ms, int64_t *out_wait_ms);
/* Read where this Host stands against its memory limit. *out_refusing is 1
   while the Host holds calls that start new work and refuses new sessions.
   *out_sessions_held counts the sessions that wait for memory now, with
   input to read or output to send.
   *out_sessions_refused and *out_sessions_ended count the sessions refused as
   they opened and the sessions ended to give memory back, since the Host began.
   A Host with no limit reads zero for each. glowcap logs none of this. */
int32_t glowcap_host_memory_standing(GlowcapHost *host, uint32_t *out_refusing, uint32_t *out_sessions_held, uint64_t *out_sessions_refused, uint64_t *out_sessions_ended);
/* Read the bytes this Host counts now into *out_allocated and its memory limit
   into *out_limit, zero when it has none (glowcap_host_set_memory_limit).
   *out_least is the least limit the Host takes now: what it has allocated, and
   no less than the room its largest frame needs. */
int32_t glowcap_host_memory(GlowcapHost *host, uint64_t *out_allocated, uint64_t *out_limit, uint64_t *out_least);
/* Begin an observation before asking the source. Supply GLOWCAP_OBSERVER_SIZE zeroed bytes for a new observer and retain them privately for all calls. Returns a nonzero ticket, or zero after close. No Host or allocation is required. */
uint64_t glowcap_host_observer_begin(uint8_t *bytes, uint64_t now);
/* Supply the source verdict for this ticket as booleans. Only CURRENT admits the sample, subject to the age limit. A superseded answer returns STALE without changing the observer. */
uint32_t glowcap_host_observer_finish(uint8_t *bytes, uint64_t ticket, uint8_t available, uint8_t changed, uint8_t resync);
/* Withdraw freshness and fence pending reads after a wake or lost attachment. */
void glowcap_host_observer_invalidate(uint8_t *bytes);
/* Permanently stop publication without releasing the caller-owned storage. The caller retires its own subscription. */
void glowcap_host_observer_close(uint8_t *bytes);
/* Query freshness with the same monotonic units as begin. A zero budget cannot certify a view. */
uint32_t glowcap_host_observer_state(const uint8_t *bytes, uint64_t now, uint64_t max_age);
/* Configure independent per-ingress queue bounds before any session or
   eventual send. Bytes include spines and queue rows. All limits are positive;
   a complete queue chunk must fit the aggregate byte allowance. No eager
   payload allocation occurs. Later reconfiguration is refused. */
int32_t glowcap_host_set_ingress_limits(GlowcapHost *host, uint32_t max_pending_turns, uint32_t max_pending_bytes, uint32_t max_chunk_bytes);
/* Mint the dialing half after an embedder has opened the byte channel for
   locator. The one locator vocabulary is taken whole: the designator keys
   duplicate-dial refusal and, on a key transport, demands the partner's durable
   key; route hints carry no semantics here because the caller's dial executor
   spent them realizing the channel. Use glowcap_host_session_open_pending_dial
   when answering a DIAL action. The host retains its own dial default for the locator's transport
   first, never displacing an advertised locator the embedder explicitly selected,
   so a bare client host dials without publishing anything. A refused open
   removes the route and selection that default added. A sealed session
   derives its Noise ephemeral from the Host's unique per-session seed under a
   separate KDF domain, so callers do not branch on transport policy or supply
   per-open entropy. The keyed op:start-session is signed under the host identity
   and encoded before this returns, so drain take_outbound (a FLUSH action is
   queued) and drive the handshake byte-fed. Host-wide aliases remain lazily
   discoverable through the new session. *out_session is host-owned.
   Release
   with glowcap_host_session_release. GLOWCAP_ERR_WOULD_BLOCK means the Host holds
   as many sessions as its session limit admits, and clears when one is released. */
int32_t glowcap_host_session_open_dialed_locator(GlowcapHost *host, const GlowcapLocatorView *locator, GlowcapHostSession **out_session);
/* Mint the dialing half for a running DIAL action after opening its byte channel.
   The ticket and route associate the session with that action while it handshakes.
   A terminating or closed host returns GLOWCAP_ERR_CLOSED. An inactive route or a
   route with a retained opening session returns GLOWCAP_ERR_INVALID_ARGUMENT.
   GLOWCAP_ERR_INTERNAL means no memory: call again as glowcap_host_next_action
   states, or give the route up. GLOWCAP_ERR_WOULD_BLOCK means the Host
   holds as many sessions as its session limit admits: call again once one is
   released, or give the route up. No refusal writes *out_session or consumes the
   attempt. To give the route up, close the channel and report
   glowcap_host_dial_failed.
   On success drive the handshake, then report glowcap_host_dialed. Release the
   session with glowcap_host_session_release. */
int32_t glowcap_host_session_open_pending_dial(GlowcapHost *host, uint64_t ticket, size_t route_index, GlowcapHostSession **out_session);
/* Mint the accepting half of a connection your listener produced.
   designator_scheme is the provider's GLOWCAP_DESIGNATOR_SCHEME_* declaration;
   server_designator is the listener's own signing designator (its key for a key
   transport, unused for an address transport); accepted_local_addr is the route
   the accept reported (NULL/0 when unavailable). The host retains the locator
   this accept would sign without displacing an acceptable location the embedder
   already selected: an explicit glowcap_host_set_advertised_locator is deployment
   policy and wins, and the accept-derived locator becomes the selection only when
   there is none. A refused open removes the route and selection it added. The
   session signs the selected snapshot even when it names
   another transport. Sealed-channel entropy follows the dialed half's Host-owned
   derivation. Host-wide aliases remain lazily discoverable, with the same flush,
   session-limit and release contract as the dialed half. */
int32_t glowcap_host_session_open_accepted(GlowcapHost *host, const uint8_t *transport, size_t transport_len, uint32_t designator_scheme, const uint8_t *server_designator, size_t server_designator_len, const uint8_t *accepted_local_addr, size_t accepted_local_addr_len, GlowcapHostSession **out_session);

/* GlowcapDialPlan.shape: open a TCP socket to host:port (tcp, clear-keyed-tcp). */
#define GLOWCAP_DIAL_SHAPE_HOST_PORT 0
/* GlowcapDialPlan.shape: peer-id open (node-id designator + addresses + reach, from the iroh locator scheme). */
#define GLOWCAP_DIAL_SHAPE_PEER_ID 1
/* GlowcapDialPlan.shape: signaling-mediated open (webrtc); no dialable address, the channel comes up through offer/answer/ICE (ADR-0035). */
#define GLOWCAP_DIAL_SHAPE_SIGNALING 2
/* GlowcapDialPlan.shape: rendezvous-bridged open (clear-keyed-relay); no dialable address, the dialer opens the relay rendezvous leg its host is configured for (ADR-0034). */
#define GLOWCAP_DIAL_SHAPE_RENDEZVOUS 3
/* GlowcapDialPlan.reach_kind (peer-id shape): the relay-less direct posture. */
#define GLOWCAP_DIAL_REACH_DIRECT 0
/* GlowcapDialPlan.reach_kind (peer-id shape): the node's own configured redeem posture. */
#define GLOWCAP_DIAL_REACH_CONFIGURED 1
/* GlowcapDialPlan.reach_kind (peer-id shape): the caller posture carried in reach_value. */
#define GLOWCAP_DIAL_REACH_EXPLICIT 2
/* glowcap_host_plan_dial posture_policy: a redeem (a DIAL action): direct when a hint is present, else the node's configured posture. */
#define GLOWCAP_DIAL_POSTURE_REDEEM 0
/* glowcap_host_plan_dial posture_policy: a connect carrying a posture in posture_value. */
#define GLOWCAP_DIAL_POSTURE_EXPLICIT 1
/* glowcap_host_plan_dial posture_policy: a connect that named no posture; a peer-id dial refuses GLOWCAP_ERR_INVALID_ARGUMENT. */
#define GLOWCAP_DIAL_POSTURE_EXPLICIT_NONE 2
/* glowcap_host_session_open_accepted designator_scheme: the listener designator names a dialable address. */
#define GLOWCAP_DESIGNATOR_SCHEME_ADDRESS 0
/* glowcap_host_session_open_accepted designator_scheme: the listener designator names a peer key. */
#define GLOWCAP_DESIGNATOR_SCHEME_KEY 1
/* glowcap_host_new local_turn_budget: the Host's finite default cap, the same one the Zig Host applies. */
#define GLOWCAP_LOCAL_TURN_BUDGET_DEFAULT 0
/* glowcap_host_new local_turn_budget: no cap. Safe only when every partner is trusted. */
#define GLOWCAP_LOCAL_TURN_BUDGET_UNBOUNDED 4294967295
/* A behavior may return OK with this out_reply.kind when its result exceeds the nesting limit. The Host reports ValueTooDeep only if it reads the reply. Never valid as an argument or child. */
#define GLOWCAP_HOST_REPLY_TOO_DEEP 2147483647
/* Minimum out_prefix capacity for glowcap_host_session_take_outbound. */
#define GLOWCAP_HOST_OUTBOUND_PREFIX_CAP 32
/* Observer byte storage. */
#define GLOWCAP_OBSERVER_SIZE 24
/* Observer state waiting. */
#define GLOWCAP_OBSERVER_WAITING 0
/* Observer state current. */
#define GLOWCAP_OBSERVER_CURRENT 1
/* Observer state stale. */
#define GLOWCAP_OBSERVER_STALE 2
/* Observer state unavailable. */
#define GLOWCAP_OBSERVER_UNAVAILABLE 3
/* Observer state closed. */
#define GLOWCAP_OBSERVER_CLOSED 4
/* Exact caller-supplied entropy length for glowcap_host_publish_durable. */
#define GLOWCAP_HOST_DURABLE_ENTROPY_LEN 16
/* Required output capacity and written length for glowcap_host_publish_durable. */
#define GLOWCAP_HOST_DURABLE_SWISS_LEN 50

/* A resolved dial from glowcap_host_plan_dial: what byte channel to open and
   how. shape (GLOWCAP_DIAL_SHAPE_*) selects the live fields: HOST_PORT fills
   host/host_len/port, PEER_ID fills addresses/addresses_len and the reachability.
   Every view borrows the transport/designator/hint the caller passed in, so
   the plan is valid only while those buffers are. */
typedef struct GlowcapDialPlan {
    /* A GLOWCAP_DIAL_SHAPE_* value. */
    uint32_t shape;
    /* HOST_PORT: the resolved TCP host (borrows the designator or hint). */
    const uint8_t *host;
    size_t host_len;
    /* HOST_PORT: the resolved TCP port. */
    uint16_t port;
    /* PEER_ID: the direct-addresses to dial (borrows the hint verbatim). */
    const uint8_t *addresses;
    size_t addresses_len;
    /* PEER_ID: a GLOWCAP_DIAL_REACH_* value. */
    uint32_t reach_kind;
    /* PEER_ID: the caller posture when reach_kind is GLOWCAP_DIAL_REACH_EXPLICIT. */
    uint32_t reach_value;
} GlowcapDialPlan;

/* Project one concrete in-flight route for ticket into out_locator, using the
   caller-owned hint_storage array. route_index comes from the DIAL action and is
   part of its report-back authority. On GLOWCAP_OK, *out_hint_count is the number
   of initialized hints and the locator plus all nested byte views remain
   Host-owned until glowcap_host_dialed / glowcap_host_dial_failed consumes that
   attempt (or Host teardown); hint_storage remains caller-owned. A null
   hint_storage with hint_capacity 0 is the size probe: when hints exist the call
   returns GLOWCAP_ERR_BUFFER_TOO_SMALL, writes the exact required capacity to
   *out_hint_count, and leaves *out_locator untouched. The locator was parsed and
   retained once when the give was accepted; no URI is reparsed and no hint is
   discarded. Unknown or stale attempts return GLOWCAP_ERR_INVALID_ARGUMENT. */
int32_t glowcap_host_pending_dial(GlowcapHost *host, uint64_t ticket, size_t route_index, GlowcapLocatorHintView *hint_storage, size_t hint_capacity, GlowcapLocatorView *out_locator, size_t *out_hint_count);
/* Borrow the live session that supplied the oldest remaining give for this
   pending dial, or write NULL when no live introducer remains (including a
   purely application-owned dial). Unknown or stale attempts return
   GLOWCAP_ERR_INVALID_ARGUMENT and leave the output untouched. A deduplicated
   dial may have several introducing sessions; this projects one source, not
   authority over the others. Bindings capture it before starting the route effect
   to select application-owned signaling context without a global capture window.
   The borrowed handle lives with that session; do not release it here. Waiter
   retirement can change a later observation; this call retains no session and
   mints no capability. */
int32_t glowcap_host_pending_dial_introducer(GlowcapHost *host, uint64_t ticket, size_t route_index, GlowcapHostSession **out_session);
/* Write the live session homing remote reference into *out_session, or NULL for
   a local, stale, foreign-Host, or closed-session capability. Bindings compare
   this result with the sending session after a call: the same session is an
   ordinary reply, while another session is the exporter reached through handoff.
   The answer comes from the reference's own Host row, with no dial-completion
   capture window. The returned handle is Host-owned and lives with that session;
   do not release it here. */
int32_t glowcap_host_reference_exporter(GlowcapHost *host, const GlowcapReference *reference, GlowcapHostSession **out_session);
/* Resolve a dial without opening a socket: the transport dispatch, designator
   validation, host:port resolution, and peer-id reachability decision, made once here
   for every binding. transport/designator are the locator's
   pieces (from glowcap_host_pending_dial or glowcap_uri_parse_peer);
   direct_addresses_hint is the locator's direct-addresses hint (NULL/0 = none);
   posture_policy is a GLOWCAP_DIAL_POSTURE_* choosing the peer-id reachability rule,
   with posture_value the caller's posture under GLOWCAP_DIAL_POSTURE_EXPLICIT.
   On GLOWCAP_OK *out_plan is filled with views borrowing the caller's buffers; a
   bad locator returns GLOWCAP_ERR_INVALID_ARGUMENT (glowcap_host_last_error
   carries which). Open the channel the plan names. For a DIAL action, call
   glowcap_host_session_open_pending_dial with its ticket and route index. For
   an explicit dial, pass the locator view to glowcap_host_session_open_dialed_locator. */
int32_t glowcap_host_plan_dial(const uint8_t *transport, size_t transport_len, const uint8_t *designator, size_t designator_len, const uint8_t *direct_addresses_hint, size_t direct_addresses_hint_len, uint32_t posture_policy, uint32_t posture_value, GlowcapDialPlan *out_plan);

/* Seal one byte-fed session's application admission and begin or escalate its
   terminal close. now_ms is the embedder's monotonic millisecond reading. The
   shared controller retains the first FINISH deadline while the embedder keeps
   feeding bytes and draining actions. This closes without releasing the handle. */
int32_t glowcap_host_session_close(GlowcapHostSession *session, const GlowcapCloseOptions *options, int64_t now_ms);
/* Apply the current monotonic clock reading to one started session close and write
   its GLOWCAP_LIFECYCLE_* phase. Expired FINISH escalates through CANCEL. CLOSED
   means the terminal transport action crossed its retryable delivery boundary; a
   timed-out close returns GLOWCAP_ERR_TIMEOUT together with CLOSED. */
int32_t glowcap_host_session_close_progress(GlowcapHostSession *session, int64_t now_ms, uint32_t *out_state);
/* Observe one session's GLOWCAP_LIFECYCLE_* phase without advancing time. CLOSED
   means the terminal transport action crossed its retryable delivery boundary while
   the retained shell remains valid for explicit release. A prior finite grace expiry
   returns GLOWCAP_ERR_TIMEOUT together with CLOSED. */
int32_t glowcap_host_session_lifecycle_state(GlowcapHostSession *session, uint32_t *out_state);
/* Release one session: its still-parked far vows break (their FAIL
   completions queue inside this call), the node retires it (stranded
   withdraws fail closed, so SIBLING sessions' vows may break here too), and
   the shell is freed. NULL is a no-op.

   The handle is valid until the call returns success. Behaviors the release runs
   can still name it: every verb that needs a live session refuses it with
   GLOWCAP_ERR_CLOSED, and glowcap_host_session_is_open answers zero. Never pass it
   to a call after that return. A refused release changed nothing and keeps the
   handle valid.

   Every refusal is GLOWCAP_ERR_INVALID_ARGUMENT and keeps the session: a call from
   inside a callback, from the wrong thread, or on a Host a driver loop drives. None
   clears with time, so correct the call and never retry it on a later drain.
   Release result: negative retains ownership, zero consumes successfully, and
   positive consumes with a failure. Use glowcap_release_result_consumed and
   glowcap_release_result_code before retrying or reporting the failure. */
int32_t glowcap_host_session_release(GlowcapHostSession *session);
/* Nonzero while the session is open: its keyed handshake has completed and nothing, its own Host included, has ended it. */
int32_t glowcap_host_session_is_open(GlowcapHostSession *session);
/* After CLOSE and a successful final write, one if the Host queued a resource
   abort and the adapter took all frames. On TCP, end writes and discard input
   until EOF or the original close deadline. Zero otherwise. This does not
   confirm delivery to the partner. */
int32_t glowcap_host_session_pressure_abort_flushed(GlowcapHostSession *session);
/* Read the complete profile this session settled with its partner into the three required GLOWCAP_CAPTP_*, GLOWCAP_CODEC_*, and GLOWCAP_FEATURE_* outputs. Before the keyed handshake opens this returns GLOWCAP_ERR_WOULD_BLOCK; after the CapTP session becomes terminal it returns GLOWCAP_ERR_CLOSED. Failure leaves all outputs untouched. */
int32_t glowcap_host_session_profile(GlowcapHostSession *session, uint32_t *out_captp_version, uint32_t *out_codec, uint32_t *out_features);
/* Borrow the exact netlayer symbol this session was opened through. Both outputs are required and remain valid until session release. This is local connection metadata, not the partner's signed locator claim. */
int32_t glowcap_host_session_transport_name(GlowcapHostSession *session, const uint8_t **out_name, size_t *out_name_len);
/* The id the live trace names this session's rows by (GlowcapTraceEvent's session), so an embedder can annotate the same session a trace consumer is watching. Stable for the session's life and never reused by this host. */
int32_t glowcap_host_session_trace_id(GlowcapHostSession *session, uint64_t *out_id);
/* Feed one inbound frame you read from your own transport (borrowed for the
   call): behavior callbacks fire and vow completions queue inside, then the
   node actions the dispatch queued pump and every touched session's outbound
   encodes. "What a refused feed means" in the header preamble reads each
   failure. A session with a sealed channel takes its bytes only through
   glowcap_host_session_feed_bytes or glowcap_host_session_feed_packet, and
   refuses this call with GLOWCAP_ERR_INVALID_ARGUMENT. Frames behind the one that
   ended a session are dropped unread, and that feed succeeds unless the frame
   itself failed. A zero-length frame, with NULL bytes or not, is no codec frame:
   it returns GLOWCAP_ERR_CODEC and aborts the session, as an empty message-framed
   packet does. NULL bytes under a nonzero length is refused
   GLOWCAP_ERR_NULL_POINTER. */
int32_t glowcap_host_session_feed(GlowcapHostSession *session, const GlowcapFrame *frame_in);
/* Feed a byte-stream chunk you read from your own transport (borrowed for the
   call). The library owns outer framing and the tail: each bare codec frame is
   one canonical Syrup byte string (decimal length, colon, body). Split prefixes
   and bodies stay buffered in the session; coalesced byte strings dispatch in
   order, each body exactly as glowcap_host_session_feed. Dispatch pauses at the
   frame that completes the keyed handshake: frames coalesced behind the hello
   wait in the session's tail while you act on the fresh session (publish, fetch),
   and glowcap_host_session_resume_feed feeds them once that post-open authority
   is installed.

   "What a refused feed means" in the header preamble reads each failure, for the
   whole chunk: a refusal that took nothing took none of it. Pressure met after any
   of the chunk was served keeps the rest in the session tail and returns success.
   A tail that cannot hold it ends the session with a resource-exhausted abort,
   and also returns success. A declared body over the session's frame cap is
   GLOWCAP_ERR_FRAME_TOO_LARGE; malformed or non-canonical outer syntax is a codec
   error. */
int32_t glowcap_host_session_feed_bytes(GlowcapHostSession *session, const uint8_t *bytes, size_t len);
/* Feed one transport packet (borrowed for the call). Byte-stream transports pass
   arbitrary chunks carrying ADR-0012's outer Syrup byte-string envelope;
   message-framed transports pass one bare codec frame per packet. The Host
   transport profile owns that choice, so embedders do not branch on concrete
   transport names. A real empty message-framed packet is malformed because it is
   not a codec frame; use glowcap_host_session_resume_feed to resume retained
   byte-stream input without supplying new transport bytes. */
int32_t glowcap_host_session_feed_packet(GlowcapHostSession *session, const uint8_t *bytes, size_t len);
/* Resume input retained by an earlier feed, without treating an empty transport
   packet as new input. Byte-stream sessions may dispatch a held tail; message-
   framed sessions have no hidden tail and no-op. Refused inside a callback.

   A failed resume reads as a failed feed does, except that the Host holds the
   input and you have no bytes to feed again:

   - GLOWCAP_ERR_WOULD_BLOCK: the session holds input it can dispatch and has too
     much output queued. Drain the output and call again.
   - GLOWCAP_ERR_INTERNAL with no last-abort: no memory. Wait
     GLOWCAP_HOST_MEMORY_RETRY_MS and call again.
   - Any failure with a last-abort: the session has ended, on this input or before
     it. The code can be GLOWCAP_ERR_CLOSED where a feed of the same bytes names
     the codec or session failure, so read the cause from the last-abort.
   - GLOWCAP_ERR_CLOSED with no last-abort: the session had already ended, and
     there is nothing to resume. */
int32_t glowcap_host_session_resume_feed(GlowcapHostSession *session);
/* Drain one transport-ready packet. Write
   out_prefix[0..*out_prefix_len] and then the owned out_frame bytes. Byte-stream
   sessions return their canonical outer Syrup prefix; message-framed sessions
   return an empty prefix and one bare codec frame. Free out_frame through
   glowcap_managed_frame_release. prefix_cap must be at least
   GLOWCAP_HOST_OUTBOUND_PREFIX_CAP; undersizing is refused before the payload
   leaves the queue. Returns GLOWCAP_OK with outputs set, or
   GLOWCAP_ERR_WOULD_BLOCK with outputs untouched. No behavior runs inside this
   call. A frame it returns can make room for input the session holds, so drain
   glowcap_host_next_action after taking and before waiting on a write: that drain
   runs the held calls. Refused inside a callback.
   glowcap_host_session_take_outbound states what a failed take means. */
int32_t glowcap_host_session_take_packet(GlowcapHostSession *session, GlowcapManagedFrame *out_frame, uint8_t *out_prefix, size_t prefix_cap, size_t *out_prefix_len);
/* Drain one transport-ready byte-stream vector. Write
   out_prefix[0..*out_prefix_len] and then the owned out_frame bytes. Clear
   sessions return their canonical outer Syrup prefix; sealed sessions return an
   empty prefix because out_frame is already wire-ready ciphertext. Free out_frame
   through glowcap_managed_frame_release. prefix_cap must be at least
   GLOWCAP_HOST_OUTBOUND_PREFIX_CAP; undersizing is refused before the payload
   leaves the queue. Returns GLOWCAP_OK with outputs set, or
   GLOWCAP_ERR_WOULD_BLOCK with outputs untouched. No behavior runs inside this
   call. A frame it returns can make room for input the session holds, so drain
   glowcap_host_next_action after taking and before waiting on a write: that drain
   runs the held calls. Refused inside a callback.

   A take that fails hands over no frame, and what it means is one of four:

   - GLOWCAP_ERR_INTERNAL with no last-abort: the handshake message or frame
     is still queued. Call glowcap_host_memory_progress and take again on
     FLUSH or after GLOWCAP_HOST_MEMORY_RETRY_MS.
   - The frame of a live session, or one its FINISH still owed, could not be sealed:
     glowcap_host_session_last_abort names the failure, the frame is lost, and the
     Host has ended the session. Report
     GLOWCAP_TRANSPORT_ABANDONED, because no write failed, and
     glowcap_host_session_transport_closed answers with the Host's failure.
   - GLOWCAP_ERR_NULL_POINTER, GLOWCAP_ERR_INVALID_ARGUMENT, or
     GLOWCAP_ERR_BUFFER_TOO_SMALL: the call was refused and took nothing.
   - A frame that a session which had already ended does not owe could not be sealed:
     anything after a CANCEL or the partner's abort, or the op:abort that ends a
     FINISH. The call returns a failure and records nothing, and the session's end
     stands. Take again: the next take finds none.

   Both failures with no last-abort ask for the same thing, another take. */
int32_t glowcap_host_session_take_outbound(GlowcapHostSession *session, GlowcapManagedFrame *out_frame, uint8_t *out_prefix, size_t prefix_cap, size_t *out_prefix_len);
/* Pop the next embedder action into *out_action, or return
   GLOWCAP_ERR_WOULD_BLOCK when none is pending. Queued Host work resumes
   before the pop, and a FLUSH first resumes input its session held for outbound
   room. Both may invoke GlowcapHostBehavior synchronously, as many other calls
   do, so record the Host with each registered behavior: a context installed
   around chosen calls misses the others. A DIAL carries ticket and route_index
   (borrow the exact pending view with glowcap_host_pending_dial).
   A SETTLE's value and a FAIL's message are host-owned until the NEXT
   glowcap_host_next_action call, which frees them. See the one loop
   rule in the header preamble. On the same Host, a callback or a pump hook
   receives GLOWCAP_ERR_INVALID_ARGUMENT from this call.

   A call that runs out of memory returns GLOWCAP_ERR_INTERNAL before it hands
   out an action. No action or authority is lost. The failure is the Host's and
   no session's, so keep the session whose task ran the drain, with its output.

   One rule covers every retry of a drain that ran out of memory. Wait
   GLOWCAP_HOST_MEMORY_RETRY_MS and make one try, at that
   fixed interval, for as long as the Host lives. An open session puts no bound on
   it and hears nothing of it. A session in its handshake keeps its handshake
   deadline, and a FINISH its grace. A session whose partner ended its stream, or
   that ended with its CLOSE still queued, has GLOWCAP_HOST_TRANSPORT_CLOSE_MS
   from the first failed drain that found it so. Then close its transport and call
   glowcap_host_session_transport_closed. Report GLOWCAP_TRANSPORT_WRITE_FAILED with
   a timed-out close as the caller's error. No other
   session is touched, and the retries go on for the work that is left.

   A DIAL, CANCEL_DIAL or NEED_GIFT_ID stays open in the Host until its answer
   is accepted, and a refused answer commits nothing. glowcap_host_dial_failed
   settles a DIAL whatever refused its other calls, glowcap_host_gift_id_failed
   settles a NEED_GIFT_ID, and only glowcap_host_dial_cancelled settles a
   CANCEL_DIAL. A dial call that returns GLOWCAP_ERR_INTERNAL met a lack of memory:
   wait GLOWCAP_HOST_MEMORY_RETRY_MS and make it again. The gift and cancel
   answers are never refused for memory. Each call names its other refusals.

   A session the Host ended is named by its own CLOSE. Held input that cannot
   resume for lack of memory fails no call. On a Host at its memory limit it
   waits for room. Otherwise it ends its session,
   glowcap_host_session_last_abort names OutOfMemory, EventServeOutOfMemory or
   StreamTailOutOfMemory, and that session's CLOSE follows. */
int32_t glowcap_host_next_action(GlowcapHost *host, GlowcapHostAction *out_action);
/* Opt-in convenience drain over glowcap_host_next_action (ADR-0022). Still pops through the pull-queue internally; does not replace
   it. hooks may be NULL (every action is discarded). *out_acted is 1 when any
   arm reported progress (optional, may be NULL). *out_yielded is 1 when the
   finite Host scheduler requested another embedder turn (optional, may be NULL);
   return to the reactor before draining again. Resuming work may invoke
   GlowcapHostBehavior synchronously before an action hook runs. A behavior finds
   its Host as glowcap_host_next_action describes, never from this call. A pop
   that fails ends the drain with the code and last error glowcap_host_next_action
   reports, and the actions already handed to hooks stay handled. A hook that
   refuses ends it with the hook's own code. Its action goes first on retry,
   except that a final memory pressure drain puts relief ahead of a refused
   DIAL. No action is lost either way and neither failure is a session's,
   so drain again. glowcap_host_next_action states when, and what bounds the
   retry. Inside a hook, the same Host refuses glowcap_host_next_action,
   glowcap_host_pump_drain, and glowcap_host_release. See GlowcapHostPumpHooks. */
int32_t glowcap_host_pump_drain(GlowcapHost *host, const GlowcapHostPumpHooks *hooks, uint32_t *out_acted, uint32_t *out_yielded);
/* Report a DIAL attempt's success with a session driven open over its route.
   If glowcap_host_session_open_pending_dial associated a session with this route,
   the report must name that session. A matching route with an incomplete
   handshake returns GLOWCAP_ERR_WOULD_BLOCK. *out_adopted is one when this route
   won the logical dial and zero when another route already won or the attempt was
   not running; the executor must close and release an unadopted session. A non-OK
   return consumes neither attempt nor session and leaves *out_adopted as the
   caller set it.

   A refused report commits nothing. GLOWCAP_ERR_WOULD_BLOCK means the
   handshake is unfinished: report again once the session is open. If the session
   ends first, its CLOSE says so. GLOWCAP_ERR_INTERNAL clears with time, as
   glowcap_host_next_action states. After any other refusal, or a session that
   ended, close and release the session and report glowcap_host_dial_failed. */
int32_t glowcap_host_dialed(GlowcapHost *host, uint64_t ticket, size_t route_index, GlowcapHostSession *session, uint8_t *out_adopted);
/* Report one DIAL attempt's failure. failure must be a GLOWCAP_ROUTE_FAILURE_* constant. Unknown values are refused.
   Only a route with no configured transport may use TRANSPORT_UNAVAILABLE. Strong identity
   routes maintain their bounded race before ordered weak fallbacks begin; waiters
   break only after every eligible route fails. The terminal cause names unavailable
   transports only when every accepted failure did. A stale or non-running attempt
   is a no-op success. GLOWCAP_ERR_INTERNAL means no memory to queue the next
   route. The attempt is still open, so report it again as glowcap_host_next_action
   states. */
int32_t glowcap_host_dial_failed(GlowcapHost *host, uint64_t ticket, size_t route_index, uint32_t failure, const uint8_t *reason, size_t reason_len);
/* Acknowledge that a CANCEL_DIAL attempt's physical operation has stopped and its
   executor state can be released. Host close remains pending until this report.
   It takes no memory, and only misuse refuses it. A dial report that returned
   GLOWCAP_OK does not stand in for it. */
int32_t glowcap_host_dial_cancelled(GlowcapHost *host, uint64_t ticket, size_t route_index);
/* Answer a NEED_GIFT_ID action with 32 caller-drawn random bytes: the host
   originates the claimed handoff and this call flushes its legs, exporter
   first. A handoff that fails here breaks its answer. One sent without an answer
   records its cause as handoff.gift in the failure journal of the Host's Context,
   and the call returns GLOWCAP_OK. Without a Context the call returns that cause.
   So GLOWCAP_ERR_INTERNAL means the ticket has settled, and no refusal clears
   with time. A misused call or a malformed id leaves the ticket pending, and
   glowcap_host_gift_id_failed settles it. A stale ticket is a no-op success. */
int32_t glowcap_host_provide_gift_id(GlowcapHost *host, uint64_t ticket, const uint8_t *gift_id, size_t gift_id_len);
/* Report that a NEED_GIFT_ID action could not obtain or provide entropy. The
   claimed handoff settles broken instead of retaining a ticket the embedder has
   already consumed. With no answer to break, the failure is recorded as
   handoff.gift in the failure journal of the Host's Context, and the call returns
   GLOWCAP_OK. Without a Context the call returns that failure, and the ticket has
   settled all the same. Only misuse refuses the call. A stale ticket is a no-op
   success. */
int32_t glowcap_host_gift_id_failed(GlowcapHost *host, uint64_t ticket);
/* Publish a hosted object a partner on this session can fetch by name (a
   swiss-number). The Host Vat owns the object; this session selects its first
   Port projection. Releasing that session does not run free. On success, free,
   if non-NULL, runs exactly once at Host teardown; a failed construction runs it
   after this call takes ownership. *out_ref receives one owned retain.
   Release it through glowcap_host_ref_release. The name stays bound. Refused
   inside a callback (ctx stays yours on a null-pointer or reentry refusal). */
int32_t glowcap_host_session_publish(GlowcapHostSession *session, const uint8_t *name, size_t name_len, GlowcapHostBehavior behavior, void *ctx, GlowcapHostCtxFree free, GlowcapReference *out_ref);
/* Spawn a hosted object in the Host Vat and create its first projection on this
   session, without a fetchable name. It becomes reachable once a reply or
   argument carries the opaque Host-scoped capability written to *out_ref. That
   reference is one owned retain, released through glowcap_host_ref_release. free,
   if non-NULL, runs exactly once: after a failed construction, when the actor is
   collected because no retain and no partner holds it, or at Host release. */
int32_t glowcap_host_session_spawn(GlowcapHostSession *session, GlowcapHostBehavior behavior, void *ctx, GlowcapHostCtxFree free, GlowcapReference *out_ref);
/* Spawn a hosted actor and adopt its first root into an owned Host reference.
   No session, alias or wire export is created. Release the returned reference
   through glowcap_host_ref_release. ctx/free follows glowcap_host_publish: null
   and reentry refusals leave ctx yours; after admission free runs exactly once
   on failure, final actor collection or Host release. */
int32_t glowcap_host_spawn(GlowcapHost *host, GlowcapHostBehavior behavior, void *ctx, GlowcapHostCtxFree free, GlowcapReference *out_ref);
/* Publish one hosted object in the Vat owned by this Host and bind name as its
   host-wide alias. Fetch lazily projects the actor onto the requesting Port; a
   deposited gift retains the exact actor and never consults the alias at
   withdrawal. The publication row owns ctx: free, if non-NULL, runs exactly once, at
   glowcap_host_release on success or before this returns on any non-OK outcome
   (the null-pointer and reentry refusals touch nothing and leave ctx yours).
   All-or-nothing over this call's own work: registration failure discards the
   fresh actor and frees ctx, so a retry starts with no partial alias or projection. */
int32_t glowcap_host_publish(GlowcapHost *host, const uint8_t *name, size_t name_len, GlowcapHostBehavior behavior, void *ctx, GlowcapHostCtxFree free);
/* Remove the host-wide alias name. Discovery-only, alias-only: a later fetch of
   the name misses on every session, while capabilities already issued, live Port
   projections, and deposited gifts keep naming the exact actor, which stays in
   the Host's Vat until glowcap_host_release. An absent alias returns
   GLOWCAP_ERR_NOT_FOUND, so a typo is loud instead of an idempotent no-op. A name
   in the reserved durable namespace is refused INVALID_ARGUMENT: minted durable
   publications leave through glowcap_host_remove_durable. */
int32_t glowcap_host_unpublish(GlowcapHost *host, const uint8_t *name, size_t name_len);
/* Publish one hosted object under a freshly minted durable swiss name: a
   reserved-prefix namespace mutable aliases structurally cannot enter,
   unpredictable, never reassigned, and removable only through
   glowcap_host_remove_durable. entropy supplies exactly GLOWCAP_HOST_DURABLE_ENTROPY_LEN caller-drawn
   random bytes (the embedder owns the entropy boundary, as for gift ids). The minted
   swiss is written into out_swiss (swiss_cap of at least GLOWCAP_HOST_DURABLE_SWISS_LEN, or
   BUFFER_TOO_SMALL and nothing published) and the written length is returned.
   ctx/free follow glowcap_host_publish's ownership exactly: null-pointer
   and reentry refusals leave ctx yours; after admission free runs exactly once,
   including on the entropy-length and BUFFER_TOO_SMALL refusals. The core stores no
   registry across processes: preserve the entropy and republish the actor with
   the same bytes at startup to reproduce the sturdyref; losing either makes the
   old name miss, fail-closed. */
int32_t glowcap_host_publish_durable(GlowcapHost *host, const uint8_t *entropy, size_t entropy_len, GlowcapHostBehavior behavior, void *ctx, GlowcapHostCtxFree free, uint8_t *out_swiss, size_t swiss_cap);
/* Publish an already-held local capability under a durable name. The
   publication retains its own root; the caller's reference stays owned by
   the caller on success and failure. Entropy and output use the same bounds
   as glowcap_host_publish_durable. Foreign capabilities are refused. */
int32_t glowcap_host_publish_reference(GlowcapHost *host, const GlowcapReference *reference, const uint8_t *entropy, size_t entropy_len, uint8_t *out_swiss, size_t swiss_cap);
/* Remove a minted durable publication: the old sturdyref misses from now on,
   while capabilities already issued and deposited gifts keep the exact actor. A
   swiss outside the durable namespace returns INVALID_ARGUMENT (mutable aliases
   leave through glowcap_host_unpublish); an unknown durable name returns
   GLOWCAP_ERR_NOT_FOUND. */
int32_t glowcap_host_remove_durable(GlowcapHost *host, const uint8_t *swiss, size_t swiss_len);
/* Fetch the partner capability published as name, minting a host vow whose id
   lands in *out_vow; the outcome arrives as that vow's SETTLE or FAIL action.
   A fulfilled far capability settles ALREADY enrolled under a node-unique
   token, recorded before the completion is queued, so a reply that
   immediately re-gifts it routes to the right exporter. Refused inside a
   callback. */
int32_t glowcap_host_session_fetch(GlowcapHostSession *session, const uint8_t *name, size_t name_len, uint64_t *out_vow);
/* Enliven the complete canonical persistent sturdyref URI (ADR-0007), minting
   a host vow whose id lands in *out_vow; the live reference arrives as that
   vow's SETTLE action. The URI form is independent of the selected session's
   negotiated profile. Its transport and designator must match that session
   before the swiss namespace is consulted or wire traffic is emitted. A
   dedup-cache hit settles before this returns; a fresh enliven rides
   bootstrap-fetch. Refused inside a callback. */
int32_t glowcap_host_session_enliven(GlowcapHostSession *session, const uint8_t *sturdyref_uri, size_t sturdyref_uri_len, uint64_t *out_vow);
/* Select-or-dial enliven of a canonical persistent sturdyref URI (ADR-0007):
   a concrete locator uses a live session already dialed for it when one is
   available. Otherwise the Host can reuse an open exporter, join a staged
   dial for the same route plan, or stage a new dial. Reporting a reached
   exporter with glowcap_host_dialed starts or joins its fetch. Reporting
   route exhaustion with glowcap_host_dial_failed breaks the waiting vows.
   If a concrete locator has a dialed session that is still handshaking,
   the Host can join a matching dial only if that dial opened the session.
   Otherwise the call returns GLOWCAP_ERR_WOULD_BLOCK while another plan's
   staged dial serves the same peer or a session reaching the peer is still
   handshaking, finishing, or cancelling. Each refusal commits nothing and
   clears when that dial settles or that session opens or terminates. The host vow id lands in *out_vow and its outcome arrives as that
   vow's SETTLE or FAIL action. A staged dial surfaces as a
   GLOWCAP_HOST_ACTION_DIAL: borrow it with glowcap_host_pending_dial and
   answer it with glowcap_host_dialed / glowcap_host_dial_failed as for a
   handoff redeem. Releasing a vow while it waits on a dial removes only that waiter.
   Alternate profile spellings use glowcap_host_enliven_for_version.
   Refused inside a callback. */
int32_t glowcap_host_enliven(GlowcapHost *host, const uint8_t *sturdyref_uri, size_t sturdyref_uri_len, uint64_t *out_vow);
/* The same Host-level select-or-dial enliven, parsing the sturdyref's swiss authority under the explicit GLOWCAP_CAPTP_* version that defined its spelling. Use this when the sturdyref arrived over a session whose settled version differs from the Host preference. Invalid versions are refused before any authority or dial state changes. */
int32_t glowcap_host_enliven_for_version(GlowcapHost *host, uint32_t captp_version, const uint8_t *sturdyref_uri, size_t sturdyref_uri_len, uint64_t *out_vow);
/* Fetch a named publication at a typed peer locator through this Host's configured profile. Session selection, dial joining and GLOWCAP_ERR_WOULD_BLOCK follow glowcap_host_enliven. An id/via locator is expanded by the Host's Node into its bounded authenticated route schedule. The caller names no CapTP version or codec. The host vow id lands in *out_vow and settles through the ordinary action queue. The locator and name are borrowed for this call; staged work retains its own copy. Refused inside a callback. */
int32_t glowcap_host_fetch_at(GlowcapHost *host, const GlowcapLocatorView *locator, const uint8_t *name, size_t name_len, uint64_t *out_vow);
/* Listen on a far capability this session holds (CapTP op:listen), minting a
   host vow whose id lands in *out_vow; the listen notification arrives as that
   vow's SETTLE or FAIL action. In 1.0, the target may be a far promise or live
   far object; a live object answers immediately. In glowcap-next, the target
   must be a far promise because shortening and settling are promise-only. A
   re-gifted promise routes to its exporter session transparently, and a give in
   the settlement auto-redeems exactly as a fetch's would. The vow is plain: a
   listen makes no claim the result is a capability. Legal inside a callback. */
int32_t glowcap_host_session_listen(GlowcapHostSession *session, const GlowcapReference *target, uint64_t *out_vow);
/* Resolve an opaque capability. An object returns one owned application retain
   in *out_reference and zero in *out_vow, without wire traffic. Release that
   retain with glowcap_host_ref_release. A promise returns a zero reference and
   a settlement vow in *out_vow; its SETTLE/FAIL may carry any value. Inline
   handoffs redeem through the Host. All pointers are required; outputs change
   only on success. Legal inside a callback. */
int32_t glowcap_host_session_resolve(GlowcapHostSession *session, const GlowcapReference *target, GlowcapReference *out_reference, uint64_t *out_vow);
/* Eventual-send through this Host without borrowing a network session. The
   actual target determines its local or foreign home. Input values borrow
   this call; the existing queue owns their copies and capability retains.
   The returned vow is await-only and settles through Host actions. Releasing
   its observer does not cancel admitted work. Refused inside a callback;
   turn_send owns that turn's transactional delivery instead. */
int32_t glowcap_host_send(GlowcapHost *host, const GlowcapReference *target, const uint8_t *verb, size_t verb_len, const GlowcapArgument *args, size_t args_len, uint64_t *out_vow);
/* Eventual-send to an opaque Host-scoped target and mint a host vow for the
   answer; the outcome arrives as that vow's SETTLE or FAIL action. The Host
   chooses local delivery or the owning exporter session. A target or nested
   argument from another Host, or a retired identity, is refused rather than
   being interpreted as a wire position. verb/args are borrowed; the host copies
   what it queues. (NULL, 0) invokes positionally. A non-null verb contributes one leading
   symbol, even with length zero. Null with nonzero length is refused. Legal inside a callback (the send
   encodes when the enclosing call unwinds). */
int32_t glowcap_host_session_send(GlowcapHostSession *session, const GlowcapReference *target, const uint8_t *verb, size_t verb_len, const GlowcapArgument *args, size_t args_len, uint64_t *out_vow);
/* Notification through the target's actual home, with no reply or vow. Input
   values borrow this call; the owning queue retains admitted work. Refused
   inside a callback, where turn_tell owns transactional delivery. */
int32_t glowcap_host_tell(GlowcapHost *host, const GlowcapReference *target, const uint8_t *verb, size_t verb_len, const GlowcapArgument *args, size_t args_len);
/* Fire-and-forget eventual-send: glowcap_host_session_send with no answer and no
   vow. Same routing, refusals, and selector-presence contract. */
int32_t glowcap_host_session_tell(GlowcapHostSession *session, const GlowcapReference *target, const uint8_t *verb, size_t verb_len, const GlowcapArgument *args, size_t args_len);
/* Promise pipelining: eventual-send to a host vow before it resolves, minting a
   new vow for this call's own answer. A local vow (a NEAR send's answer) has no
   wire answer to pipeline against and is refused GLOWCAP_ERR_INVALID_ARGUMENT
   (NotPipelineable); an unknown vow reports GLOWCAP_ERR_NOT_FOUND. The
   selector-presence contract is glowcap_host_session_send's. */
int32_t glowcap_host_vow_send(GlowcapHost *host, uint64_t vow, const uint8_t *verb, size_t verb_len, const GlowcapArgument *args, size_t args_len, uint64_t *out_vow);
/* Fire-and-forget promise-pipelined send: glowcap_host_vow_send with no answer
   and no returned vow. Same target, argument, and selector-presence contract. */
int32_t glowcap_host_vow_tell(GlowcapHost *host, uint64_t vow, const uint8_t *verb, size_t verb_len, const GlowcapArgument *args, size_t args_len);
/* Release one public Host vow. Settlement does not consume the handle: until
   this call succeeds it remains a valid promise-pipeline target, including after
   a fast peer has resolved it. Releasing a far answer emits op:gc-answers; a local
   answer only drops its Host observer. A row already retired with its session is
   a wire-free success. A refusal consumes nothing, and
   glowcap_host_ref_release states which refusals to retry, and that a callback
   may not release a vow. Single-thread affinity applies: finalizers park the id for the owning runtime
   loop rather than calling this directly.
   Release result: negative retains ownership, zero consumes successfully, and
   positive consumes with a failure. Use glowcap_release_result_consumed and
   glowcap_release_result_code before retrying or reporting the failure. */
int32_t glowcap_host_vow_release(GlowcapHost *host, uint64_t vow);
/* A public Host vow as a capability (ADR-0068): one application retain lands in
   *out_reference, released with glowcap_host_ref_release. Passed as a send
   argument it travels as a promise this Host exports and settles when the vow
   does, in any state the vow is in until its handle is released: a settled
   vow's promise settles to the completion the Host kept, breaks when that
   completion names a capability released since, and a broken one breaks the
   receiver's promise with its reason. A partner receives that exported promise,
   never this Host's open answer. The same vow asked twice is one capability
   retained once more. A vow for a send between two actors of this Host
   passes on the same way, as a promise no session's close ends. An unknown
   vow reports GLOWCAP_ERR_NOT_FOUND. Legal inside a callback. */
int32_t glowcap_host_vow_capability(GlowcapHost *host, uint64_t vow, GlowcapReference *out_reference);
/* Pipeline an op:index projection against a far host vow, minting a new vow for
   the projected element. Same local-vow and unknown-vow refusals as
   glowcap_host_vow_send; an index above INT64_MAX is refused
   GLOWCAP_ERR_INVALID_ARGUMENT (the wire index is a signed integer). */
int32_t glowcap_host_vow_index(GlowcapHost *host, uint64_t vow, uint64_t index, uint64_t *out_vow);
/* Pipeline an op:untag projection against a far host vow, minting a new vow for
   the unwrapped payload (a single-value Tagged unwraps to that value; a
   variadic one to its value list). tag is borrowed. */
int32_t glowcap_host_vow_untag(GlowcapHost *host, uint64_t vow, const uint8_t *tag, size_t tag_len, uint64_t *out_vow);
/* Pipeline an op:get projection against a far host vow, minting a new vow for
   the named Struct field. Same local-vow and unknown-vow refusals as
   glowcap_host_vow_send; field is borrowed. */
int32_t glowcap_host_vow_get(GlowcapHost *host, uint64_t vow, const uint8_t *field, size_t field_len, uint64_t *out_vow);
/* Install (or clear, with a NULL callback) the live trace: the host reports
   its own session opens, every message's verb in both directions, and session
   closes through callback, on the host's one thread. Views in the event are
   borrowed for the call. The callback must call no host-driving verb. */
int32_t glowcap_host_set_trace(GlowcapHost *host, GlowcapTraceCallback callback, void *ctx);
/* Install (or clear, with a zero capacity) the drained live trace: the host
   captures each fact into a fixed ring of capacity records, each holding up to
   payload_cap bytes of that record's strings, and the embedder pops them with
   glowcap_host_next_trace. This is the route for an embedder that cannot hand
   the library a function pointer. Nothing here grows: a full ring drops the
   newest record and reports the count on the next one it captures, so tracing
   never makes the protocol wait. */
int32_t glowcap_host_set_trace_queue(GlowcapHost *host, size_t capacity, size_t payload_cap);
/* Pop the oldest captured trace record into out_event. Its string views point
   into the queue and stay valid until the next glowcap_host_next_trace call or
   until glowcap_host_set_trace_queue replaces the queue, the same borrow
   glowcap_host_next_action carries. The record keeps its slot until then. Returns
   GLOWCAP_ERR_WOULD_BLOCK when nothing is captured, so an embedder drains in a
   loop until it sees that code. */
int32_t glowcap_host_next_trace(GlowcapHost *host, GlowcapTraceEvent *out_event);
/* Settle a resolver vow fulfilled with one capability-free value (a value
   naming a capability refuses whole; owning-thread capability values use
   resolver_fulfill_value instead). Top-level: refused inside a callback; the
   settle runs the deferred answers and pumps the sessions they dirtied. A
   successful settle consumes the resolver; preparation failure is retryable.
   A consumed resolver refuses a second settle as INVALID_ARGUMENT, and an id
   this host never minted refuses as NOT_FOUND. */
int32_t glowcap_host_resolver_fulfill(GlowcapHost *host, uint64_t resolver_id, const GlowcapArgument *value);
/* Fulfill a deferred answer with an owning-thread application value.
   Capabilities are projected in the original caller session, using ordinary
   handoff staging for foreign authority. Failed preparation preserves the
   resolver for retry. Top-level and
   consume-on-success, like resolver_fulfill. Plain worker/mailbox data continues
   to use resolver_fulfill. */
int32_t glowcap_host_resolver_fulfill_value(GlowcapHost *host, uint64_t resolver_id, const GlowcapArgument *value);
/* Settle a resolver vow broken with a diagnostic borrowed for the call. The
   same top-level, consume-on-success contract as
   glowcap_host_resolver_fulfill. */
int32_t glowcap_host_resolver_break(GlowcapHost *host, uint64_t resolver_id, const uint8_t *message, size_t message_len);
/* Abandon a deferred answer, top-level. A resolver already consumed by
   session teardown or settlement is complete cleanup. The
   rule of glowcap_host_ref_release covers a negative result. GLOWCAP_ERR_INTERNAL
   (no memory) clears with time and keeps the resolver, so abandon it again later.
   No other result clears: an unminted id is GLOWCAP_ERR_NOT_FOUND, and a call
   inside a callback is GLOWCAP_ERR_INVALID_ARGUMENT. Nothing is sent before this
   returns, so it never returns GLOWCAP_ERR_WOULD_BLOCK. */
int32_t glowcap_host_resolver_abandon(GlowcapHost *host, uint64_t resolver_id, const uint8_t *message, size_t message_len);
/* Borrow the session that delivered this callback turn: the one whose Port
   carried it, or the one an in-Host forwarder such as a Loam endpoint continued
   across a local hop. Work the application itself originated succeeds with a
   null session. A nonnull handle is Host-owned and lives with that session; do
   not release it. This identifies the arriving connection without
   reconstructing delivery state outside the core. */
int32_t glowcap_host_turn_session(GlowcapHostTurn *turn, GlowcapHostSession **out_session);
/* From inside a behavior callback, forward this turn's call to an opaque
   Host-scoped target and let this object's own answer settle on the forwarded
   result. This is the caretaker/attenuator primitive. The Host resolves the target and
   every nested capability; a stale or foreign-Host identity is refused. In an
   eventual or wire-served turn the real answer rides the forwarded vow,
   *out_reply gets a void placeholder, and the vat ignores *out_reply after you
   return: whatever it holds then neither fails the turn nor lowers a reference.
   In a near-call turn *out_reply gets the target's real reply, which the vat
   reads as this behavior's own. Pass your behavior's own out_reply and return
   GLOWCAP_OK. The written reply is BORROWED and valid until the next turn verb
   or drive on this host.
   The selector-presence contract is glowcap_host_session_send's. */
int32_t glowcap_host_turn_forward(GlowcapHostTurn *turn, const GlowcapReference *target, const uint8_t *verb, size_t verb_len, const GlowcapArgument *args, size_t args_len, GlowcapArgument *out_reply);
/* Write 1 to *out_has_answer when the call that runs this turn carries an
   answer, or 0 for a tell. The turn is left as it was, so a behavior can refuse
   a tell before it defers anything. A turn that has already deferred or
   forwarded its answer still reports 1. Refusal zeros the output. A near call,
   whose reply returns with the behavior, is refused as glowcap_host_turn_defer
   refuses it. */
int32_t glowcap_host_turn_has_answer(GlowcapHostTurn *turn, uint32_t *out_has_answer);
/* Atomically defer this turn's answer onto a fresh resolver vow (ADR-0014).
   *out_resolver_id receives the one-shot settle authority used by
   glowcap_host_resolver_fulfill / _break. All rows and the forward listener are
   reserved before publication, so refusal leaves no live resolver and no
   forwarded effect. The behavior returns normally after success; its return
   value resolves nothing once the turn is deferred. */
int32_t glowcap_host_turn_defer(GlowcapHostTurn *turn, uint64_t *out_resolver_id);
/* Defer an answered call; a tell succeeds with zero and creates no resolver.
   Nonzero IDs carry the same one-shot authority as glowcap_host_turn_defer.
   Refusal zeros the output and leaves the current turn unchanged. */
int32_t glowcap_host_turn_defer_if_answer(GlowcapHostTurn *turn, uint64_t *out_resolver_id);
/* From inside a behavior callback, eventual-send to target and mint a Host
   vow for the answer. Trusted local callbacks use the target's actual local
   or foreign home; wire callbacks use their Session routing. Local public
   vows settle through Host actions and support release, without a wire
   pipeline or raw wire listener. Delivery commits with the enclosing turn.
   The selector-presence contract is glowcap_host_session_send's. */
int32_t glowcap_host_turn_send(GlowcapHostTurn *turn, const GlowcapReference *target, const uint8_t *verb, size_t verb_len, const GlowcapArgument *args, size_t args_len, uint64_t *out_vow);
/* From inside a behavior callback, fire-and-forget eventual-send:
   glowcap_host_turn_send with no answer and no vow. Same selector-presence contract. */
int32_t glowcap_host_turn_tell(GlowcapHostTurn *turn, const GlowcapReference *target, const uint8_t *verb, size_t verb_len, const GlowcapArgument *args, size_t args_len);
/* From inside a behavior callback, spawn a hosted object in the Host Vat and
   create its first projection on the Port that delivered this turn. This is how a
   served factory mints a capability it replies with (a task board's create, a
   caretaker wrapping a target), the turn-time form of
   glowcap_host_session_spawn, with the same reference and free contract. *out_ref
   is ready to ride this turn's own reply. */
int32_t glowcap_host_turn_spawn(GlowcapHostTurn *turn, GlowcapHostBehavior behavior, void *ctx, GlowcapHostCtxFree free, GlowcapReference *out_ref);
/* From inside a behavior callback, break this turn's own answer with message.
   This is how a behavior refuses with a diagnostic, since a non-OK return settles the
   answer broken with only a generic reason. A wire answer breaks inside this
   call; a local eventual answer breaks when its turn unwinds. A tell has
   no answer, so the Host's Context keeps the message for
   glowcap_context_next_failure. Leave out_reply untouched and return GLOWCAP_OK from the behavior, whose return value then resolves
   nothing. This verb takes no code. A behavior that returns a non-OK code after
   it keeps message, drops the sends its turn made, and gives a tell's record
   that code. message is borrowed and copied. */
int32_t glowcap_host_turn_break(GlowcapHostTurn *turn, const uint8_t *message, size_t message_len);
/* Own another application occurrence of a live capability on its owning Host.
   On success *out_reference names the same opaque identity with one independent
   retain, released through glowcap_host_ref_release. Failure leaves the output
   and existing retains unchanged. The Host must still admit application work.
   No inspection, remote call or wire export occurs. Legal inside a callback. */
int32_t glowcap_host_ref_retain(GlowcapHost *host, const GlowcapReference *ref, GlowcapReference *out_reference);
/* Release delta application retains on one opaque Host capability. The Host
   resolves the owning session and emits any required op:gc-exports itself; the
   caller never pairs a capability with a session-local wire position. If that
   session already closed, its already-issued application units remain releaseable
   as wire-free success. Once its transport is reported closed, a send, tell, or
   listen naming the reference returns GLOWCAP_ERR_CLOSED. Once the session is
   released, retaining it does too, and as an argument it is stale. A fully
   released or foreign-Host identity is refused. OK consumes the release; any later
   pump cleanup failure becomes typed session close and must not invite a duplicate
   release. Single-thread affinity applies: never call this from a finalizer
   thread.

   One rule covers a negative result here, from glowcap_host_vow_release and from
   glowcap_host_session_release. GLOWCAP_ERR_INTERNAL (no memory) and
   GLOWCAP_ERR_WOULD_BLOCK (the session's output is full) clear with time: keep the
   occurrence and release it again later. No other result clears, so record it once
   and drop the occurrence. Never retry it, and never return it from another
   call. A session's release takes no memory and sends nothing, so it returns neither
   code and is never retried.

   A reference may be released inside a callback, and its message leaves when the
   enclosing call unwinds. A vow and a session may not: that is
   GLOWCAP_ERR_INVALID_ARGUMENT and releases nothing, so release them after the
   callback returns.
   Release result: negative retains ownership, zero consumes successfully, and
   positive consumes with a failure. Use glowcap_release_result_consumed and
   glowcap_release_result_code before retrying or reporting the failure. */
int32_t glowcap_host_ref_release(GlowcapHost *host, const GlowcapReference *ref, uint64_t delta);
/* Look up name on the session first, then among Host aliases. Return
   GLOWCAP_ERR_NOT_FOUND when neither has it. Each success writes one owned
   retain to *out_ref, even for repeated looks at the same actor. Release it
   through glowcap_host_ref_release. */
int32_t glowcap_host_session_published_ref(GlowcapHostSession *session, const uint8_t *name, size_t name_len, GlowcapReference *out_ref);
/* Break every far vow currently parked on session, queueing each vow's FAIL
   completion inside this call with the partner's retained abort diagnostic when
   one arrived and message otherwise. The session remains open to later work; use
   glowcap_host_session_transport_closed when the byte channel is gone. */
int32_t glowcap_host_session_break_far_vows(GlowcapHostSession *session, const uint8_t *message, size_t message_len);
/* Report that this session's transport is gone, and learn which failure the
   session ended with. The Host seals session admission, retires its routing
   authority, and queues each pending far vow's FAIL completion inside this call,
   using the partner's retained abort diagnostic when one arrived and message
   otherwise.

   transport_end says how the transport ended:

   - GLOWCAP_TRANSPORT_ENDED: the partner ended its stream. Feed every byte it
     carried first: the Host judges only the bytes it was given. That includes
     bytes a feed refused with GLOWCAP_ERR_WOULD_BLOCK or for lack of memory, and
     a tail held behind the hello, which glowcap_host_session_resume_feed serves. Then drain actions and finish the
     writer.
   - GLOWCAP_TRANSPORT_READ_FAILED: a read failed.
   - GLOWCAP_TRANSPORT_WRITE_FAILED: a write failed. A caller whose read and write
     both failed, or whose deadline closed the transport, reports this one.
   - GLOWCAP_TRANSPORT_ABANDONED: the caller let go of a transport that had not
     failed, also after a refused feed or a failed take. This abandons what the
     session still held, as a CANCEL does, except the output a FINISH promised to
     send. It needs no close first.

   frames_unwritten counts the frames and packets the caller took from
   glowcap_host_session_take_outbound or glowcap_host_session_take_packet and has not finished writing. A caller
   that buffers counts every frame it has not flushed to the transport. A take that
   failed gave it no frame to count.

   GLOWCAP_OK says the report was accepted, the session is retired, and
   *out_outcome names its end. The caller keeps its own transport error, which
   the Host never sees, and needs no state of its own to place it:

   - GLOWCAP_SESSION_END_CLEAN: no failure. Drop a read error.
   - GLOWCAP_SESSION_END_TRANSPORT: the caller's transport error is the session's.
   - GLOWCAP_SESSION_END_TRANSPORT_DISCARDED: so is it here, and the discard
     glowcap_host_session_last_abort names is its consequence.
   - GLOWCAP_SESSION_END_SESSION: the session's error is the one
     glowcap_host_session_last_abort names. A transport error of the caller's is
     its consequence.

   The first of these rules that applies decides:

   1. The Host ended the session for its own failure, such as a refused frame, a
      frame it could not seal, or no memory for held input: SESSION. Nothing later
      changes this answer or its cause, a FINISH that runs out of its grace included.
   2. The caller abandoned the transport: CLEAN, or SESSION when a FINISH within its
      grace still owed output.
   3. The session discards received input or queued output: SESSION after
      GLOWCAP_TRANSPORT_ENDED, otherwise TRANSPORT_DISCARDED.
   4. A write failed: TRANSPORT.
   5. A read failed: TRANSPORT, unless something had already closed the session. Then
      it is CLEAN: the application closed the session or its Host with a FINISH or a
      CANCEL, the partner's op:abort had ended it, or the Host had dropped it as its
      second session with that partner or as one opened only for a handoff that
      failed. A frame still in flight is decided by its own write.
   6. Otherwise CLEAN.

   The Host sees whether an ended stream stopped inside a frame, so a caller
   reports GLOWCAP_TRANSPORT_ENDED and need not check. While nothing has closed
   the session, a stream cut there is a failed read whose error the Host names: the
   outcome is SESSION, the last-abort name is TruncatedFrame, and a discard is its
   secondary error. Once something has closed the session the partial frame counts
   for nothing.

   The last-abort name of a discard is ReceivedInputDiscarded for received input
   the application never saw, or QueuedOutputDiscarded. When both are discarded
   the input is the cause and the output its secondary error. Input counts only
   while nothing has closed the session. Output is what the Host still holds for
   the partner and the unwritten frames. It counts on an open session, and through
   a FINISH of the session or the Host. It does not count in a handshake, after a
   CANCEL, or after a FINISH that ran out of its grace. A frame the partner is not
   owed is no discard, queued or unwritten: the op:abort that ends a FINISH, and an
   op:gc-exports or op:gc-answers, whose tables end with the session. Count such
   frames like any other, because the Host knows which they are.

   A partner's op:abort is no failure of this side:
   glowcap_host_session_partner_abort reads its reason. A partner that ends its
   stream before the session opened, and not inside a frame, leaves a CLEAN end, and
   glowcap_host_session_is_open is still zero, so an opener reports the closed
   connection itself.

   A repeated report of the same end returns the same outcome. Refused arguments, a
   call from inside a callback, and a call from the wrong thread retire nothing and
   leave *out_outcome as it was. Memory remains owned until
   glowcap_host_session_release. */
int32_t glowcap_host_session_transport_closed(GlowcapHostSession *session, const uint8_t *message, size_t message_len, uint32_t transport_end, uint32_t frames_unwritten, uint32_t *out_outcome);
/* Record the exporter locator to embed in gives whose exporter is session, overriding the session record. Null clears the override; otherwise the Host validates and clones the borrowed locator view. */
int32_t glowcap_host_session_set_exporter_location(GlowcapHostSession *session, const GlowcapLocatorView *locator);
/* Read the failure recorded on this session into *out (the shared
   GlowcapLastAbort layout; byte views process-static, never freed). Returns
   GLOWCAP_OK when one has been recorded, or GLOWCAP_ERR_WOULD_BLOCK when none has.
   The code of a failed call names the failure's family; this names the member.

   The failure that ended the session is the cause, and any other is counted as
   secondary, whichever came first. After a failed feed, resume or take it says
   whether that call ended the session, as each of them states. Once the transport
   is reported, glowcap_host_session_transport_closed says whose failure it is: one
   can stand beside a CLEAN end, when something failed after another cause had
   closed the session, such as a cleanup, and it is then no error of the session. */
int32_t glowcap_host_session_last_abort(GlowcapHostSession *session, GlowcapLastAbort *out);
/* Read the PARTNER'S retained op:abort: the abort kind's wire name (a
   process-static view, e.g. "ProtocolError") into
   *out_kind_name / *out_kind_name_len, and up to cap bytes of its bounded
   diagnostic into out_msg, with the retained length in *out_len. Returns
   GLOWCAP_ERR_WOULD_BLOCK when no partner abort has arrived. Any out-pointer
   may be NULL to skip that piece. */
int32_t glowcap_host_session_partner_abort(GlowcapHostSession *session, const uint8_t **out_kind_name, size_t *out_kind_name_len, uint8_t *out_msg, size_t cap, size_t *out_len);
/* The partner identity this session's handshake proved: the partner's session
   public key, the location designator it signed, and the verbatim
   <ocapn-peer> record those came from.

   This answers "who am I talking to" without taking the partner's word for
   it. A keyed op:start-session carries an Ed25519 signature over the
   partner's own <my-location> record, and the engine verifies that
   signature before the session opens and before any of these bytes are
   learned. The signed span covers the whole location record, so designator
   is bound to session_key by the same signature. An application can require
   that a locator a caller CLAIMS names the key that caller actually proved,
   and refuse a mismatch.

   Views are session-owned. The bytes are written once when the partner's
   handshake half arrives and are never rewritten, so they stay valid until
   glowcap_host_session_release, or until the host is torn down. */
typedef struct GlowcapPartnerIdentity {
    /* The partner's session public key. Always present on GLOWCAP_OK. */
    const uint8_t *session_key;
    size_t session_key_len;
    /* The designator the partner signed, or NULL when its location carried none. */
    const uint8_t *designator;
    size_t designator_len;
    /* The verbatim location record, or NULL when the apply path captured none. */
    const uint8_t *locator_record;
    size_t locator_record_len;
    /* How the durable identity in designator was authenticated, one of the
GLOWCAP_DURABLE_PROVENANCE_* values. It is derived from the evidence this one
session holds, never from its transport's name, so two sessions on the same
transport can answer differently.

Session identity, durable identity, and this provenance are three separate
facts: a caller that requires a proved durable peer reads this, never a
comparison of designator against session_key. Each session draws its own
signing key, so a session key is not an identity and the two never match. */
    uint32_t provenance;
} GlowcapPartnerIdentity;

/* Borrow this session's verified partner identity into *out: the partner's
   session public key, the location designator it signed, and the verbatim
   location record those came from.

   A GLOWCAP_OK return always means the signature was checked. Before the
   partner's op:start-session has arrived with a key this returns
   GLOWCAP_ERR_WOULD_BLOCK, and a session opened without partner verification
   returns GLOWCAP_ERR_SESSION rather than an identity nothing proved. That
   refusal is the contract: you cannot read an unverified identity through this
   entry point, so you never have to remember to ask whether the bytes were
   checked. */
int32_t glowcap_host_session_partner_identity(GlowcapHostSession *session, GlowcapPartnerIdentity *out);
/* Testify what the code that realized this connection proved about its far
   end: designator is the durable key that proof names, as a locator writes it.
   An iroh listener passes what glowcap_iroh_conn_remote_node_id read off the
   QUIC handshake; a WebRTC peer passes the identity its signaling
   authorized.

   This library realizes nothing at the byte-fed tier. You own the sockets, so
   you are the realizer, and this is the only way that proof reaches a session.
   Without it the session reports unauthenticated durable provenance.

   Call it after opening the session and before feeding the first partner byte.
   GLOWCAP_ERR_SESSION means the partner's op:start-session was already applied,
   so the proof is too late to weigh. GLOWCAP_ERR_INVALID_ARGUMENT means the
   designator does not spell a durable key, or names a different key from one
   this connection's realizer already asserted. Asserting the same key twice is
   the same statement made twice and succeeds. */
int32_t glowcap_host_session_bind_verified_channel_key(GlowcapHostSession *session, const uint8_t *designator, size_t designator_len);
/* Read the calling thread's last glowcap_host_* error, the host sibling of
   glowcap_last_error, from this archive's own per-thread slot. A NULL buffer or zero capacity queries the length. Otherwise at most capacity minus one bytes and a NUL are written. The return is the full message length, so a complete read needs a capacity of at least that length plus one. Every status-returning call clears the slot before validation; read it immediately after a failing call, and treat zero length as no additional detail. */
size_t glowcap_host_last_error(uint8_t *out_buf, size_t cap);
/* Copy the preceding Host operation's failure metadata without clearing it. A null output is a no-op. Zero fields mean no named failure. Diagnostic text never establishes provenance. */
void glowcap_host_last_error_cause(GlowcapBreakCause *out_cause);
/* Clear the calling thread's glowcap_host_* last-error slot. */
void glowcap_host_clear_last_error(void);

#ifdef __cplusplus
}
#endif

#endif /* GLOWCAP_HOST_H */
