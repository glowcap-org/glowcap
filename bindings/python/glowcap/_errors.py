"""Internal: the typed error hierarchy and version/diagnostics helpers.

The public base :class:`GlowcapError` with its typed :class:`AbortDetail`, the
actor-layer :class:`VowBroken` / :class:`FetchFailed`, and the ``_check`` guard
every wrapper routes a return code through. Re-exported from the
:mod:`glowcap` package. Import from there.
"""

from __future__ import annotations

import ctypes
from collections.abc import Callable, Iterable
from dataclasses import dataclass
from typing import TYPE_CHECKING

from . import _constants as _abi
from ._ffi_host import _host
from ._ffi_ocapn import _BreakCause, _lib, _read_last_error

if TYPE_CHECKING:
    from ._carrier_failure import CarrierFailure

_OK = _abi.OK


def abi_version() -> tuple[int, int, int]:
    """The linked library's ``(major, minor, patch)`` ABI version.

    Compare it with ``VERSION_MAJOR``, ``VERSION_MINOR``, and ``VERSION_PATCH``,
    the header constants the binding was built against.
    """
    major = ctypes.c_uint32()
    minor = ctypes.c_uint32()
    patch = ctypes.c_uint32()
    _lib.glowcap_abi_version(ctypes.byref(major), ctypes.byref(minor), ctypes.byref(patch))
    return (major.value, minor.value, patch.value)


def last_error() -> str | None:
    """The calling thread's last error message, or ``None`` when there is none."""
    return _read_last_error(_lib.glowcap_last_error)


def _abort_domain_label(domain: int) -> str:
    """Map ``GlowcapLastAbort.domain`` to the host label the waist defines."""
    if domain == _abi.ABORT_DOMAIN_CODEC:
        return "codec"
    if domain == _abi.ABORT_DOMAIN_SESSION:
        return "session"
    if domain == _abi.ABORT_DOMAIN_FOREIGN:
        return "foreign"
    raise GlowcapError(_abi.ERR_INTERNAL, f"glowcap ABI returned unknown abort domain {domain}")


@dataclass(frozen=True)
class AbortDetail:
    """The typed cause of a peer's most recent local dispatch failure, the
    counterpart of the C ABI's ``GlowcapLastAbort``. ``domain`` names the layer
    that refused (``"codec"``, ``"session"``, or ``"foreign"``), ``kind`` the
    projected ``op:abort`` kind when one exists, ``message`` the static
    diagnostic, ``error_name`` the originating error, and
    ``abort_delivery_error_name`` a failure publishing the terminal abort,
    and ``secondary_error_name`` / ``secondary_error_count`` the bounded
    cleanup or consequence failures that followed the originating error."""

    domain: str
    kind: str | None
    message: str
    error_name: str
    abort_delivery_error_name: str | None
    secondary_error_name: str | None
    secondary_error_count: int


@dataclass(frozen=True)
class PartnerAbort:
    """The partner's ``op:abort``: its wire kind name (for example
    ``"ProtocolError"``) and its diagnostic, bounded by the Host."""

    kind: str
    message: str


class GlowcapError(Exception):
    """Base of every exception glowcap raises, carrying a negative
    ``GLOWCAP_ERR_*`` code.

    For a failed FFI call, the per-thread error message is captured at raise
    time (the message is thread-local and may be overwritten by a later call)
    and shown by ``str(err)``. ``cause`` records the core's typed diagnosis;
    partner text cannot establish a local cause. When the
    Host refused an inbound frame or ended the session for a failure of its
    own, ``abort`` carries the typed :class:`AbortDetail` naming which layer
    failed and why.
    """

    def __init__(
        self,
        code: int,
        message: str | None = None,
        abort: AbortDetail | None = None,
        cause: _abi.BreakCause | tuple[int, int, int] = _abi.BreakCause(),
    ):
        decoded = cause if isinstance(cause, _abi.BreakCause) else _abi.BreakCause.from_fields(*cause)
        self.cause = decoded if decoded is not None else _abi.BreakCause()
        label = self.cause.label()
        display = f"{label}: {message}" if label and message else label or message
        if display:
            super().__init__(f"glowcap error {code}: {display}")
        else:
            super().__init__(f"glowcap error {code}")
        self.code = code
        self.message = message
        self.abort = abort
        self.carrier_failure: CarrierFailure | None = None
        self.secondary: tuple[BaseException, ...] = ()
        self.secondary_count = 0
        if decoded is None:
            _retain_cleanup_failure(self, GlowcapError(_abi.ERR_INTERNAL, f"unknown failure metadata {cause}"))

    @staticmethod
    def transport_unavailable(detail: str) -> GlowcapError:
        """A connector cannot realize this route in its configuration, before opening a channel."""
        return GlowcapError(_abi.ERR_INVALID_ARGUMENT, detail, cause=_abi.RouteFailure.TRANSPORT_UNAVAILABLE.cause())

    def application_message(self) -> str | None:
        """Application protocol text, excluding runtime diagnostics and operation wrappers."""
        return self.message if self.code == _abi.ERR_BROKEN and self.cause.is_application() else None

    def is_publication_not_found(self) -> bool:
        """A typed local miss or the partner's exact bootstrap fetch refusal."""
        return self.code == _abi.ERR_BROKEN and self.cause.is_publication_not_found(self.message)

    def is_peer_identity_unverified(self) -> bool:
        """The redeem required identity proof the partner did not supply."""
        return self.cause.is_peer_identity_unverified()

    def is_exporter_unreachable(self) -> bool:
        """Every route to the named exporter failed."""
        return self.cause.is_exporter_unreachable()


_FAILURE_CHAIN_CAP = _abi.BINDING_SECONDARY_FAILURE_CAP


def _break_reason(error: BaseException) -> str:
    """The text a broken answer carries for a behavior's exception."""
    try:
        text = str(error)
        if text:
            return str.__str__(text)
    except BaseException:
        # tolerant: a behavior can raise an exception that refuses conversion.
        pass
    try:
        return str.__str__(type(error).__name__)
    except BaseException:
        # tolerant: even the name can be a metaclass property.
        return "Exception"


def _break_bytes(message: str) -> bytes:
    """Escape lone surrogates from file names without losing the diagnostic."""
    return str.encode(message, "utf-8", "backslashreplace")


def _retain_cleanup_failure(primary: BaseException, cleanup: BaseException) -> BaseException:
    """Retain a later FFI cleanup failure without replacing its cause."""
    try:
        total = getattr(primary, "secondary_count", 0)
        retained = getattr(primary, "secondary", ())
        if type(total) is not int or total < 0:
            total = 0
        if not isinstance(retained, tuple):
            retained = ()
        setattr(primary, "secondary_count", min((1 << 32) - 1, total + 1))
        if len(retained) < _FAILURE_CHAIN_CAP:
            setattr(primary, "secondary", retained + (cleanup,))
    except BaseException:
        # Slot-only application exceptions may refuse package metadata. Python's
        # standard exception note remains a truthful, if less structured,
        # fallback while the original object stays authoritative.
        try:
            BaseException.add_note(primary, f"additional glowcap cleanup failure: {cleanup}")
        except BaseException:
            pass  # attachment cannot replace the authoritative primary
    return primary


def _run_every_step(steps: Iterable[Callable[[], object]]) -> None:
    """Run each step in order whatever an earlier one raised, then raise the
    first failure with each later one retained on it. The first failure is
    primary, an interrupt included."""
    first: BaseException | None = None
    for step in steps:
        try:
            step()
        except BaseException as error:
            if first is None:
                first = error
            elif error is not first:
                _retain_cleanup_failure(first, error)
    if first is not None:
        raise first


def _retain_terminal_failure(retained: list[BaseException], total: int, error: BaseException) -> int:
    """Retain bounded exact failures and return the saturated observation count.

    Re-projecting a retained exception object is idempotent. Overflow objects
    are not retained, so their repeated observations can count more than once.
    Operation labels cannot deduplicate distinct failures of the same operation.
    """
    if any(previous is error for previous in retained):
        return total
    total = min((1 << 32) - 1, total + 1)
    if len(retained) < _FAILURE_CHAIN_CAP:
        retained.append(error)
    return total


class TerminalFailures:
    """One owner's ledger of exact terminal failures in observation order.

    Retention is bounded by :func:`_retain_terminal_failure`, which also keeps
    the saturated count of observations, overflow included."""

    __slots__ = ("_count", "_retained")

    def __init__(self) -> None:
        self._retained: list[BaseException] = []
        self._count = 0

    def record(self, error: BaseException) -> None:
        self._count = _retain_terminal_failure(self._retained, self._count, error)

    def snapshot(self) -> tuple[BaseException, ...]:
        return tuple(self._retained)

    @property
    def count(self) -> int:
        return self._count

    def raise_first(self) -> None:
        """Raise the first retained failure, which is authoritative, if any."""
        if self._retained:
            raise self._retained[0]


def _check(code: int) -> None:
    if code != _OK:
        # Capture the thread-local message now, before any later call clobbers it.
        raise GlowcapError(code, last_error())


def _host_last_error() -> str | None:
    """The calling thread's last ``glowcap_host_*`` error message, or ``None``
    when there is none. The driver archive keeps its own thread-local slot, so
    a host call's diagnostic is read here and never from the core family's
    :func:`last_error`."""
    return _read_last_error(_host.glowcap_host_last_error)


def _host_failure_cause() -> tuple[int, int, int]:
    """The calling thread's typed Host cause, captured before the next verb."""
    raw = _BreakCause()
    _host.glowcap_host_last_error_cause(ctypes.byref(raw))
    return raw.origin, raw.reason, raw.context


def _host_error(code: int) -> GlowcapError:
    """A failed ``glowcap_host_*`` call as a typed error, its diagnostic and
    typed cause read from the driver archive's own slots. An empty message
    slot reads as a placeholder naming the code."""
    message = _host_last_error()
    if message is None:
        message = f"host call failed (code {code})"
    return GlowcapError(code, message, cause=_host_failure_cause())


def _release_failure(result: int, error: Callable[[int], GlowcapError] = _host_error) -> GlowcapError | None:
    """The failure of a release that consumed its handle, or ``None``. A
    refusal raises, because the caller still owns the handle."""
    if result == _OK:
        return None
    failure = error(_abi.release_result_code(result))
    if not _abi.release_result_consumed(result):
        raise failure
    return failure


def _check_host(code: int) -> None:
    """Like :func:`_check`, for ``glowcap_host_*`` calls."""
    if code != _OK:
        raise _host_error(code)


class VowBroken(GlowcapError):
    """Raised when an awaited vow settles broken. ``reason`` is the partner's
    break reason.

    A :class:`GlowcapError` whose ``code`` is ``ERR_BROKEN``, the same contract
    as the other bindings' break errors, so ``except GlowcapError`` with a
    ``code`` check classifies a break exactly like a C ABI failure."""

    def __init__(self, reason: str, cause: _abi.BreakCause | tuple[int, int, int] = _abi.BreakCause()):
        super().__init__(_abi.ERR_BROKEN, reason, cause=cause)
        self.reason = reason


def _vow_failure(code: int, reason: str, cause: tuple[int, int, int]) -> GlowcapError:
    """Project a core-issued vow failure code into the typed hierarchy."""
    return VowBroken(reason, cause) if code == _abi.ERR_BROKEN else GlowcapError(code, reason, cause=cause)


class FetchFailed(GlowcapError):
    """Raised when a ``fetch`` settles, but not with a capability.

    This is the application-level outcome, the partner answered, and the
    answer was not a reference, distinct from a marshalling failure or a
    broken promise. ``operation`` is ``"fetch"`` or ``"enliven"``. The name or
    sturdyref the call asked for holds a swissnum, which is the authority
    itself, so the failure carries neither: its text may travel on as another
    promise's break reason. ``code`` is ``ERR_BROKEN``, as in TypeScript. Rust
    and Racket have no separate type and report the same outcome as a Broken
    error."""

    def __init__(self, operation: str):
        super().__init__(_abi.ERR_BROKEN, f"{operation} did not resolve to a capability")
        self.operation = operation
