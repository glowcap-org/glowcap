"""Internal: the behavior trampoline, the ONE FFI callback in the binding.

Every hosted object: a :meth:`Session.spawn` / :meth:`Session.publish`
actor, a caretaker or attenuator proxy, or a Host publication registers here
and shares a single process-lifetime ``GlowcapHostBehavior`` whose ctx is the
entry's registry id packed as a pointer-sized integer. A Host-spawned actor
also passes the shared ``free`` callback, which returns its entry when the
actor is collected. Every other registration passes NULL and lasts until its
Host closes.
Settlements never cross the C boundary as callbacks. They ride the action
queue (SETTLE/FAIL, :mod:`glowcap._host`).

Reply discipline: the vat reads ``out_reply``'s payload after the
trampoline returns, so the marshalled reply's buffers are retained in the
module's one keep slot until the next reply on this thread replaces it, which
happens inside a later callback, so the reply outlives the library call that
ran this one. A raised exception must NEVER cross the
``CFUNCTYPE`` boundary (ctypes would print it and return garbage), so every
raise, an attenuator's ``Attenuated``, a revoked caretaker's ``Revoked``, an
unknown-method error, crosses as ``glowcap_host_turn_break`` carrying the
exception's own words. A bare non-OK return would flatten them into a generic
reason. A :class:`Forward` return maps onto ``glowcap_host_turn_forward`` (the
caretaker/attenuator primitive): a target hosted by the same Host composes in
process, and a far target defers the answer onto the forwarded send's vow.
"""

from __future__ import annotations

import ctypes
import inspect
import threading
import weakref
from collections.abc import Callable
from dataclasses import dataclass

from . import _constants as _abi
from ._abi_value import _arg_from_c, _arg_to_c, _args_to_c, _ref_to_c
from ._errors import GlowcapError, VowBroken, _check_host, _host_last_error
from ._ffi_host import _host, _HostBehavior, _HostCtxFree, _selector_buf
from ._ffi_ocapn import _Argument, _byte_buf, _Reference
from ._promise import PromiseState, RemotePromise, _FarArguments, _send_far
from ._value import Forward, Ref, _ref_from_id

_OK = _abi.OK


@dataclass
class _BehaviorEntry:
    """One hosted object's behavior, its Host, and its Host-local resolver.

    The Host is named at registration, so a turn knows its Host whichever
    library call runs it. Any call that finishes queued work can run one.

    The resolver lets a :class:`Forward` chain, such as a caretaker over an
    attenuator, compose in process. A Host publication has no resolver until a session
    projects it and records that Host identity in the shared hosted index.
    """

    run: Callable
    # Resolve a local Host capability id to its entry, or None when the entry
    # has not joined the Host's local-composition index.
    resolve_local: Callable[[int], _BehaviorEntry | None] | None
    # The Host capability a session spawn indexed this entry under, so the
    # library's free callback retires that row with the entry.
    hosted_id: int | None = None
    # The Host this entry is registered with, which retains the entry. Weak, so
    # the pair forms no cycle that would delay the Host's own release.
    host: weakref.ref | None = None


# Process-global callback lookup is weak: the owning Host strongly retains each
# entry, so a behavior that closes over that Host forms a collectable Host-local
# cycle rather than a process-global root. Host.close removes the weak rows
# deterministically after FFI teardown. A registration that passed the library
# _HOSTED_FREE also leaves at that callback.
#
# Every Host on every thread shares the id counter, so taking an id and
# claiming its rows happen under one lock: a shared id would let one actor's
# free retire another's live entry. The lock is reentrant because a Host
# finalizer can run during an allocation inside it, on the same thread, and
# its release fires _HOSTED_FREE. No FFI call or owner callback runs under it.
_registry: weakref.WeakValueDictionary[int, _BehaviorEntry] = weakref.WeakValueDictionary()
_registry_lock = threading.RLock()
_next_id = 1


def _register_behavior(entry: _BehaviorEntry, host: object) -> int:
    """Register a hosted object's behavior, returning the ctx id to pass as the
    trampoline's ctx pointer. ``host`` runs its turns, and is told through
    ``_ffi_behavior_released`` when the library frees the registration."""
    global _next_id
    entry.host = weakref.ref(host)
    with _registry_lock:
        ctx_id = _next_id
        _next_id += 1
        _registry[ctx_id] = entry
    return ctx_id


def _unregister_behavior(ctx_id: int) -> None:
    """Drop a hosted object's registry entry. Idempotent, so a refused mint and
    the library's free callback may both run it."""
    with _registry_lock:
        _registry.pop(ctx_id, None)


def _release_ffi_behavior(ctx: int | None) -> None:
    # The library's GlowcapHostCtxFree: it runs once per admitted registration,
    # at collection, a failed mint, or Host release, and may call no glowcap_host_*
    # function. Dict pops cannot raise, so nothing crosses the C boundary.
    ctx_id = ctx or 0
    with _registry_lock:
        entry = _registry.pop(ctx_id, None)
    host = _entry_host(entry) if entry is not None else None
    if host is not None:
        host._ffi_behavior_released(ctx_id)


# Module-lifetime for the same reason as _TRAMPOLINE: the library may call it
# for as long as any Host holds a Host-spawned actor.
_HOSTED_FREE = _HostCtxFree(_release_ffi_behavior)


def _entry_host(entry: _BehaviorEntry):
    """The live Host ``entry`` is registered with, or None once it is gone."""
    return entry.host() if entry.host is not None else None


def _entry_for(ctx_id: int | None) -> _BehaviorEntry | None:
    """The entry behind a ctx id, for in-process :class:`Forward` composition."""
    return _registry.get(ctx_id) if ctx_id is not None else None


def _chase_local_forwards(entry: _BehaviorEntry, result):
    """Chase a behavior's result through the locally hosted :class:`Forward`
    prefix: while it forwards to a near target the current entry's own
    Host owns, run that behavior in the same turn (a caretaker over an
    attenuator composes exactly as it does over the wire). Returns the
    terminal: a plain value, or the first :class:`Forward` whose target is
    not hosted here (far, promise, or an unknown near id), which each caller
    defers its own way: the trampoline through the host's turn-forward,
    ``send`` onto the forwarded send's wire reply, ``tell`` as a far tell."""
    # The wire path defers each hop onto a fresh turn, so a forward cycle
    # there loops asynchronously; the local chase runs hops synchronously and
    # must bound them, or a caretaker forwarding to itself spins this loop
    # forever. Legitimate proxy chains are a handful deep.
    hops = 0
    while isinstance(result, Forward):
        hops += 1
        if hops > _abi.MAX_LOCAL_FORWARD_HOPS:
            raise RuntimeError(_abi.FORWARD_CYCLE_MESSAGE)
        target = result.target._live()
        inner = None
        if entry.resolve_local is not None:
            inner = entry.resolve_local(target.id)
        if inner is None:
            return result
        entry = inner
        result = inner.run(result.verb, result.args)
    return result


def _run_hosted(entry: _BehaviorEntry, verb: str | None, args: list, turn: tuple[int, object] | None = None):
    """Run a hosted behavior and chase the local Forward prefix. ``turn`` is
    the library's turn and its Host, latched as the current turn for the
    duration. Local send/tell omit it."""
    if turn is None:
        return _chase_local_forwards(entry, entry.run(verb, args))
    prev = getattr(_turn_state, "current_turn", None)
    _turn_state.current_turn = turn
    try:
        return _chase_local_forwards(entry, entry.run(verb, args))
    finally:
        _turn_state.current_turn = prev


def _send_local(session, ctx: int, verb: str | None, args: list) -> RemotePromise:
    # The local arm of `send`: run the hosted behavior on first observation
    # and settle from its result. A `Forward` to another object this side
    # hosts composes in process; a `Forward` to a far target defers onto
    # session.send's wire reply (ADR-0016); a raise settles broken with the
    # behavior's own words.
    async def begin(delivery):
        try:
            entry = _entry_for(ctx)
            if entry is None:
                raise VowBroken("no such hosted object")
            result = _run_hosted(entry, verb, args)
            if isinstance(result, Forward):
                return await delivery.follow(
                    session.send(result.target, result.verb, result.args), session.host.schedule_on_loop
                )
            if inspect.isawaitable(result):
                # A local send to an async behavior awaits it; the
                # resolver machinery is only for wire-served turns.
                return await result
            return result
        except GlowcapError:
            raise
        except Exception as error:
            raise VowBroken(str(error) or type(error).__name__)

    return RemotePromise(PromiseState.local(), begin)


async def _tell_local(session, ctx: int, verb: str | None, args: list) -> None:
    # The local arm of `tell`: discard the result; a surviving Forward
    # continues as a far tell. Behavior failures have no answer to break and
    # therefore enter the Host's central callerless-failure seam.
    try:
        entry = _entry_for(ctx)
        result = None
        if entry is not None:
            result = _run_hosted(entry, verb, args)
        if inspect.isawaitable(result):
            # Await so an async behavior's raise lands here instead of
            # surfacing as a never-awaited coroutine warning.
            await result
    except Exception as error:
        session.host._record_callerless_failure("tell.behavior", error)
        return
    if isinstance(result, Forward):
        # The caller of tell remains the recipient for forwarding/I/O failure.
        await session.tell(result.target, result.verb, result.args)


# The turn context while a hosted object's trampoline runs: the opaque
# GlowcapHostTurn* and the Host that owns the turn, or None outside any turn.
# `Session.spawn` reads it to pick the
# turn-time spawn over the top-level one (which the host refuses inside a
# callback); the action drain reads it to defer to the enclosing verb's
# unwind. Behaviors are synchronous, so no task switch can happen between the
# set and read; thread-local state keeps distinct Hosts driven on separate
# threads independent.
_turn_state = threading.local()


def _turn_arriving_session(host, turn: int):
    """Resolve the core-owned turn to its Session wrapper, or to ``host``.

    The turn is authoritative for ingress. A local turn and an internal
    redeemed session have no public wrapper, in which case Host identity still
    supports turn verbs and async settlement while per-session policy remains
    absent.
    """
    out = ctypes.c_void_p()
    _check_host(_host.glowcap_host_turn_session(turn, ctypes.byref(out)))
    return host.get_session(out.value) or host


def _current_turn_for(session: object) -> int | None:
    """The current turn pointer when it belongs to ``session``'s Host."""
    return _current_host_turn(getattr(session, "host", None))


def _current_host_turn(host: object) -> int | None:
    """The current turn pointer when it belongs to ``host``."""
    current_turn = getattr(_turn_state, "current_turn", None)
    if current_turn is not None and host is not None and current_turn[1] is host:
        return current_turn[0]
    return None


def _inside_turn() -> bool:
    """Whether ANY hosted turn is running: the drain defers while one is (the
    host refuses the driving verbs inside a callback. Everything enqueued pumps
    when the enclosing call unwinds)."""
    return getattr(_turn_state, "current_turn", None) is not None


def _observe(observer: Callable[[], None]) -> None:
    """Run a trace observer the host called, which holds the host as a turn
    does."""
    prev = getattr(_turn_state, "observing", False)
    _turn_state.observing = True
    try:
        observer()
    finally:
        _turn_state.observing = prev


def _inside_callback() -> bool:
    """Whether the host is calling out, to a turn or to a trace observer. It
    refuses a session's closed-transport report and its release until then."""
    return _inside_turn() or getattr(_turn_state, "observing", False)


# The most recent reply's marshalled argument and its pinned buffers, retained
# across the trampoline's return so the host's read of the reply sees live
# memory. One slot suffices: the host reads a reply before it enters another
# behavior, and only a later reply overwrites this slot.
_reply_state = threading.local()


def _turn_break(turn: int, message: str) -> int:
    # Break this turn's answer with the actor's own diagnostic and return the
    # code the trampoline hands back (OK: the break already settled the answer).
    data = message.encode()
    buf, ptr = _byte_buf(data)
    rc = _host.glowcap_host_turn_break(turn, ptr, len(data))
    return _OK if rc == _OK else rc


def _settle_reply(host, turn: int, result, out_reply) -> int:
    # Resolve a behavior's already-chased result into the turn's answer: a
    # plain value (None is the void ack) marshals into the reply slot; a
    # surviving `Forward` defers through the host's turn-forward; an
    # awaitable (an async behavior) defers onto a resolver vow ``host``
    # settles when the awaitable completes.
    if inspect.isawaitable(result):
        if not host._defer_turn_to_awaitable(turn, result):
            return _turn_break(turn, _host_last_error() or "deferral refused")
        # The behavior's own reply is a void placeholder; the real answer
        # rides the resolver vow.
        void_keep: list = []
        void_arg = _arg_to_c(None, void_keep)
        ctypes.memmove(out_reply, ctypes.byref(void_arg), ctypes.sizeof(_Argument))
        _reply_state.last_reply_keep = (void_arg, void_keep)
        return _OK
    if isinstance(result, Forward):
        # The host forwards: the real answer rides the forwarded send's vow and
        # out_reply gets a void placeholder. Buffers stay pinned by `keep`
        # until the synchronous call returns.
        keep: list = []
        ref = _ref_to_c(result.target)
        vbuf, vptr, verb_len = _selector_buf(result.verb)
        arr, count = _args_to_c(result.args, keep)
        rc = _host.glowcap_host_turn_forward(turn, ctypes.byref(ref), vptr, verb_len, arr, count, out_reply)
        if rc != _OK:
            return _turn_break(turn, _host_last_error() or "forward refused")
        return _OK
    # A plain value (None marshals as the void ack). The keep slot pins the
    # marshalled struct and every child buffer it points at across the return.
    keep = []
    c_arg = _arg_to_c(result, keep)
    ctypes.memmove(out_reply, ctypes.byref(c_arg), ctypes.sizeof(_Argument))
    _reply_state.last_reply_keep = (c_arg, keep)
    return _OK


def _trampoline_body(ctx, turn, verb_ptr, verb_len, args_ptr, args_len, out_reply) -> int:
    # The shared trampoline body. Nothing may raise across the C frame,
    # KeyboardInterrupt and CancelledError included: a failure that even the
    # break cannot report (an exception whose text raises, a failed encode)
    # returns ERR_INTERNAL, which the Host settles as a generic break.
    try:
        return _run_turn(ctx, turn, verb_ptr, verb_len, args_ptr, args_len, out_reply)
    except BaseException as error:
        try:
            return _turn_break(turn, _break_reason(error))
        except BaseException:
            # tolerant: the Host breaks the answer with its generic reason;
            # only the behavior's own diagnostic text is lost.
            return _abi.ERR_INTERNAL


def _break_reason(error: BaseException) -> str:
    try:
        return str(error) or type(error).__name__
    except BaseException:
        # tolerant: an exception whose text raises still names its type.
        return type(error).__name__


def _run_turn(ctx, turn, verb_ptr, verb_len, args_ptr, args_len, out_reply) -> int:
    # Decode the deliver, run the entry under the turn context, and settle the
    # reply; a behavior's failure breaks the answer with its own text.
    entry = _registry.get(ctx or 0)
    if entry is None:
        return _turn_break(turn, "no such hosted object")
    host = _entry_host(entry)
    if host is None:
        return _turn_break(turn, "the hosted object's Host is gone")
    try:
        arriving = _turn_arriving_session(host, turn)
        verb = ctypes.string_at(verb_ptr, verb_len).decode(errors="replace") if verb_ptr else None
        args = [_arg_from_c(args_ptr[i]) for i in range(args_len)]
        refusal = host._refuse_tell_at_cap(turn, args)
        if refusal is not None:
            # The Host records the returned code with the break's text. A
            # non-OK return drops what the turn sent, and no behavior ran.
            broke = _turn_break(turn, str(refusal))
            return _abi.WOULD_BLOCK if broke == _OK else broke
        if getattr(arriving, "gc_enabled", False):
            getattr(arriving, "gc").track_arguments(args)
        return _settle_reply(host, turn, _run_hosted(entry, verb, args, turn=(turn, host)), out_reply)
    except BaseException as error:
        return _turn_break(turn, _break_reason(error))


# The one FFI callback, module-lifetime by construction: a per-spawn
# CFUNCTYPE the GC collected would be a dangling C pointer, and the host may
# deliver for as long as the process hosts objects.
_TRAMPOLINE = _HostBehavior(_trampoline_body)


def _turn_spawn(turn: int, ctx_id: int, free) -> int:
    """Spawn a hosted object from INSIDE a turn: the turn-time form the host
    allows where the top-level spawn is refused. Returns its opaque Host id.
    ``free`` is the library's destructor for ``ctx_id``."""
    out = _Reference()
    _check_host(_host.glowcap_host_turn_spawn(turn, _TRAMPOLINE, ctypes.c_void_p(ctx_id), free, ctypes.byref(out)))
    return out.id


def _caretaker_proxy(spawn, target: Ref) -> Caretaker:
    # ADR-0016 caretaker: spawn a proxy that forwards to `target` until
    # revoke(), then breaks every call Revoked.
    live = [True]

    def proxy_behavior(verb: str | None, args: list):
        if not live[0]:
            raise ValueError("Revoked")
        return Forward(target, verb, args)

    return Caretaker(spawn(proxy_behavior), live)


def _attenuate_proxy(spawn, target: Ref, verbs: list) -> Ref:
    # ADR-0016 attenuator: spawn a proxy that forwards only allow-listed
    # verbs and breaks every other call Attenuated.
    allowed = set(verbs)

    def proxy_behavior(verb: str | None, args: list):
        if verb not in allowed:
            raise ValueError("Attenuated")
        return Forward(target, verb, args)

    return spawn(proxy_behavior)


async def _tell_far(session, target: Ref | RemotePromise, verb: str | None, args: list) -> None:
    # Far tell mint: encode args, call glowcap_host_session_tell, kick the drain. Local
    # targets stay behind _dispatch_tell / _tell_local.
    vbuf, vptr, verb_len = _selector_buf(verb)
    with _FarArguments(session.host, args) as (arr, count):
        if isinstance(target, RemotePromise):
            source_vow = target.far_vow(session.host)
            _check_host(_host.glowcap_host_vow_tell(session.host.raw, source_vow, vptr, verb_len, arr, count))
        else:
            ref = _ref_to_c(target)
            _check_host(_host.glowcap_host_session_tell(session.raw, ctypes.byref(ref), vptr, verb_len, arr, count))
    await session.host.kick_actions()


def _dispatch_send(session, target, verb: str | None, args) -> RemotePromise:
    # Near-hosted vs far send dispatch: a self-hosted near runs _send_local,
    # everything else mints through _send_far. Session keeps guard/drain + the
    # CapTP verb; this owns the routing if.
    if isinstance(target, Ref):
        ctx = session.hosted.get(target._live().id)
        if ctx is not None:
            return _send_local(session, ctx, verb, list(args))
    return _send_far(session, target, verb, args)


async def _dispatch_tell(session, target: Ref | RemotePromise, verb: str | None, args) -> None:
    # Near-hosted vs far tell dispatch: a self-hosted near runs _tell_local,
    # everything else mints through _tell_far.
    if isinstance(target, Ref):
        ctx = session.hosted.get(target._live().id)
        if ctx is not None:
            await _tell_local(session, ctx, verb, list(args))
            return
    await _tell_far(session, target, verb, args)


def _actor_entry(session, behavior) -> _BehaviorEntry:
    # The entry local Forward chains compose through in process and an
    # arriving Port runs in a turn.
    hosted = session.hosted
    return _BehaviorEntry(run=behavior, resolve_local=lambda ref_id: _entry_for(hosted.get(ref_id)))


def _spawn_hosted(session, behavior) -> Ref:
    # Register + mint a top-level or turn-time spawn; records the Host id so
    # local Forward composition finds it.
    turn = _current_turn_for(session)
    if turn is None:
        session.guard_open()
    entry = _actor_entry(session, behavior)
    ctx = session.host._register_behavior(entry)
    try:
        if turn is not None:
            ref_id = _turn_spawn(turn, ctx, _HOSTED_FREE)
        else:
            out = _Reference()
            _check_host(
                _host.glowcap_host_session_spawn(
                    session.raw, _TRAMPOLINE, ctypes.c_void_p(ctx), _HOSTED_FREE, ctypes.byref(out)
                )
            )
            ref_id = out.id
    except BaseException:
        # The library frees an admitted registration on failure and leaves a
        # null or reentry refusal with us. Unregistering is idempotent with
        # that free, so both outcomes end with no entry.
        session.host._unregister_behavior(ctx)
        raise
    entry.hosted_id = ref_id
    session.hosted[ref_id] = ctx
    return session.host.gc.adopt_ref(ref_id)


def _publish_hosted(session, name: str, behavior) -> Ref:
    # Register + publish by swiss name; records the Host id in hosted.
    session.guard_open()
    ctx = session.host._register_behavior(_actor_entry(session, behavior))
    swiss = name.encode()
    buf, ptr = _byte_buf(swiss)
    out = _Reference()
    try:
        _check_host(
            _host.glowcap_host_session_publish(
                session.raw, ptr, len(swiss), _TRAMPOLINE, ctypes.c_void_p(ctx), None, ctypes.byref(out)
            )
        )
    except BaseException:
        # free = NULL: the C tier never owns the row, so a refused publish
        # must drop it here or the registry pins the behavior forever.
        session.host._unregister_behavior(ctx)
        raise
    ref_id = out.id
    session.hosted[ref_id] = ctx
    return _ref_from_id(ref_id)


class Caretaker:
    """A revocable caretaker over a capability (ADR-0016), returned by
    :meth:`Session.caretaker`. Hand :attr:`proxy` to a partner. Call
    :meth:`revoke` to sever it, after which every call through the proxy breaks
    with ``Revoked``."""

    def __init__(self, proxy: Ref, live: list):
        self.proxy = proxy
        self._live = live

    def revoke(self) -> None:
        """Sever the proxy: subsequent calls through it break with ``Revoked``.
        Idempotent."""
        self._live[0] = False
