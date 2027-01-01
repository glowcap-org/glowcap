"""The TCP transport package, glowcap's ``libglowcap_net_transport_tcp``
archive.

Dial and listen through :class:`glowcap.Runtime` with the sealed provider, whose
default profile is ``noise-tcp``:

    async with Runtime.open(providers=[tcp.provider()]) as runtime:
        session = await runtime.connect(locator)

This module also owns the async listeners: :attr:`noise.listen` for the sealed
profile, :attr:`clear_keyed.listen`, and :func:`glowcap.tcp.listen`. Each registers
only its own profile. ``clear-keyed-tcp`` and plain ``tcp`` are cleartext with no peer
proof, so each is an explicit opt-in.

The archive also exports a blocking frame shuttle over one kernel socket, with
its own thread-local last-error. It speaks plain cleartext ``tcp`` whatever the
config's profiles say, and suits tests and peers that speak nothing else:

    from glowcap.tcp import TcpNetlayer

    with TcpNetlayer() as nl:
        listener = nl.listen("127.0.0.1", 0)
        conn = nl.connect("127.0.0.1", listener.port())
        conn.write_frame(frame)
"""

from __future__ import annotations

import asyncio
import ctypes
import threading
from dataclasses import dataclass, field
from typing import TYPE_CHECKING

from ._constants import release_result_code

if TYPE_CHECKING:
    from ._host import Host

from ._abi_value import _DEFAULT_CODEC, _c_uint, _codec_id
from ._constants import (
    BINDING_STREAM_READ_CHUNK_BYTES,
    HINT_DIRECT_ADDRESSES,
    RAW_TRANSPORT_DEFAULT_FRAME_CAP,
    TCP_PROFILE_CLEAR_KEYED_TCP,
    TCP_PROFILE_NOISE_TCP,
    TCP_PROFILE_TCP,
    TRANSPORT_CLEAR_KEYED_TCP,
    TRANSPORT_NOISE_TCP,
    TRANSPORT_TCP,
)
from ._constants import OK as _OK
from ._errors import GlowcapError
from ._ffi import FfiHandle, _ChildRetiringNetlayer, _TransportChild
from ._ffi_ocapn import _borrowed_byte_frame, _copy_managed_frame, _ManagedFrame, _read_last_error, _str_buf
from ._ffi_tcp import _tcp_lib, _TcpConfig, _TcpStreamOptions
from ._locator import Locator, designator_host_port
from ._socket_address import address_designator
from ._tcp_listen import Server, listen_profile
from ._transport import Connector, Provider, _rollback_failed_provider

__all__ = [
    "Server",
    "TcpNetlayer",
    "TcpListener",
    "TcpConnection",
    "Config",
    "plain",
    "StreamOptions",
    "Keepalive",
    "address_designator",
    "locator",
    "listen",
    "clear_keyed",
    "noise",
    "provider",
    "connector",
]


@dataclass(frozen=True)
class Keepalive:
    """TCP keepalive window. Every field is required when enabled."""

    idle_seconds: int
    interval_seconds: int
    count: int


@dataclass(frozen=True)
class StreamOptions:
    """Policy for one stream. ``None`` at an operation inherits the provider."""

    keepalive: Keepalive | None = None


def _stream_options(value: StreamOptions) -> _TcpStreamOptions:
    keepalive = value.keepalive
    if keepalive is None:
        return _TcpStreamOptions()
    return _TcpStreamOptions(
        _c_uint("keepalive idle_seconds", keepalive.idle_seconds, ctypes.c_uint32),
        _c_uint("keepalive interval_seconds", keepalive.interval_seconds, ctypes.c_uint32),
        _c_uint("keepalive count", keepalive.count, ctypes.c_uint32),
    )


def _stream_options_ptr(value: StreamOptions | None):
    if value is None:
        return None, None
    raw = _stream_options(value)
    return raw, ctypes.byref(raw)


class _TcpByteChannel:
    """One asyncio TCP stream as the byte-fed Host transport."""

    def __init__(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        self._reader = reader
        self._writer = writer
        self._reading = False
        self._read_finished: asyncio.Future[None] | None = None
        self._discarding = False

    async def read(self) -> bytes | None:
        self._reading = True
        try:
            chunk = await self._reader.read(BINDING_STREAM_READ_CHUNK_BYTES)
            return None if self._discarding else chunk or None
        finally:
            self._reading = False
            finished = self._read_finished
            if finished is not None and not finished.done():
                finished.set_result(None)

    async def write(self, data: bytes) -> None:
        self._writer.write(data)
        await self._writer.drain()

    def close(self) -> None:
        self._writer.close()

    def _close_after_abort(self) -> None:
        """Hand the existing reader to the terminal coordinator after FIN.

        Only Session's successfully flushed pressure abort selects this path.
        Its original close deadline still owns aborting a partner without EOF.
        """
        if self._writer.is_closing():
            return
        self._discarding = True
        if self._reading:
            self._read_finished = asyncio.get_running_loop().create_future()
        try:
            self._writer.write_eof()
        except BaseException:
            self._writer.close()
            raise

    def abort(self) -> None:
        """Drop the stream with whatever it still buffers. A close waits for
        the partner to read those bytes, and this ends that wait."""
        self._writer.transport.abort()

    async def wait_closed(self) -> None:
        if self._discarding:
            try:
                # The pump can already be inside read(). It returns no protocol
                # input and relinquishes the StreamReader before we use it.
                if self._read_finished is not None:
                    await self._read_finished
                while await self._reader.read(BINDING_STREAM_READ_CHUNK_BYTES):
                    pass
            finally:
                self._writer.close()
        await self._writer.wait_closed()


async def _open_byte_channel(host: str, port: int) -> _TcpByteChannel:
    """Open the runtime-owned TCP channel used by a byte-fed Host."""
    reader, writer = await asyncio.open_connection(host, port)
    return _TcpByteChannel(reader, writer)


def locator(host: str, port: int) -> Locator:
    """Build the plain TCP profile's typed OCapN locator."""
    return Locator(TRANSPORT_TCP, address_designator(host, port), {}, "boolean-false")


class _PlainProfile:
    """The cleartext ``tcp`` profile: its ``profile`` bit, locator, and listener."""

    __slots__ = ("_transport", "profile")

    def __init__(self) -> None:
        self._transport = TRANSPORT_TCP
        self.profile = TCP_PROFILE_TCP

    def locator(self, host: str, port: int) -> Locator:
        return locator(host, port)

    async def listen(self, bind_host: str, port: int = 0, **options) -> Server:
        return await listen(bind_host, port, **options)


class _KeyAddressedProfile:
    __slots__ = ("_transport", "profile")

    def __init__(self, transport: str, profile: int) -> None:
        self._transport = transport
        self.profile = profile

    def locator(self, designator: str, host: str, port: int) -> Locator:
        """Build this key-addressed TCP profile's typed locator."""
        return Locator(self._transport, designator, {HINT_DIRECT_ADDRESSES: address_designator(host, port)}, "map")

    async def listen(
        self,
        bind_host: str,
        port: int = 0,
        *,
        seed: bytes | None = None,
        codec: str | None = None,
        advertised_host: str | None = None,
        host: Host | None = None,
        stream: StreamOptions = StreamOptions(),
    ) -> Server:
        """Bind this key-addressed profile through a provider that registers only it."""
        return await listen_profile(self, bind_host, port, seed, codec, advertised_host, host, stream)


plain = _PlainProfile()
clear_keyed = _KeyAddressedProfile(TRANSPORT_CLEAR_KEYED_TCP, TCP_PROFILE_CLEAR_KEYED_TCP)
noise = _KeyAddressedProfile(TRANSPORT_NOISE_TCP, TCP_PROFILE_NOISE_TCP)

_Profile = _PlainProfile | _KeyAddressedProfile


async def listen(
    bind_host: str,
    port: int = 0,
    *,
    host: Host | None = None,
    codec: str | None = None,
    advertised_host: str | None = None,
    stream: StreamOptions | None = None,
) -> Server:
    """Bind a driver-owned TCP listener, optionally adopting ``host``."""
    return await listen_profile(plain, bind_host, port, None, codec, advertised_host, host, stream)


@dataclass(frozen=True)
class Config:
    """Defaults inherited by every stream in the TCP provider package.

    ``profiles`` lists the profile values the provider registers: any of
    :data:`plain`, :data:`clear_keyed`, and :data:`noise`. It defaults to ``(noise,)``.
    Plain ``tcp`` and ``clear-keyed-tcp`` are cleartext with no peer proof, so each is
    an explicit opt-in. The list limits which TCP profiles this provider
    registers. Other providers still dial their own transports. The raw
    :class:`TcpNetlayer` ``listen`` and ``connect`` verbs speak plain ``tcp`` and
    are independent of the list.

    The C library refuses an empty list with ``ERR_INVALID_ARGUMENT`` when the
    netlayer is created, which is when a provider is installed.
    """

    stream: StreamOptions = StreamOptions()
    profiles: tuple[_Profile, ...] = field(default_factory=lambda: (noise,))


def _profile_bits(profiles: tuple[_Profile, ...]) -> int:
    bits = 0
    for profile in profiles:
        bits |= profile.profile
    return bits


def _tcp_last_error() -> str | None:
    """The calling thread's last error message from the TCP transport archive
    (``libglowcap_net_transport_tcp``), or ``None`` when there is none. The
    transport keeps its own thread-local slot, so a tcp call's diagnostic is
    read here and never from the core family's :func:`glowcap.last_error`."""
    return _read_last_error(_tcp_lib.glowcap_tcp_last_error)


def _check_tcp(code: int) -> None:
    """Like :func:`glowcap._check`, but reads the TCP transport's own
    thread-local last-error rather than the unrelated core one."""
    if code != _OK:
        raise GlowcapError(code, _tcp_last_error())


def _release_connection(raw) -> None:
    _check_tcp(release_result_code(_tcp_lib.glowcap_tcp_conn_release(raw, None, 0, None)))


def _shutdown_connection(raw) -> None:
    _check_tcp(_tcp_lib.glowcap_tcp_conn_shutdown(raw))


def _release_listener(raw) -> None:
    _tcp_lib.glowcap_tcp_listener_release(raw)


def _release_netlayer(raw) -> None:
    _tcp_lib.glowcap_tcp_netlayer_release(raw)


class TcpConnection(_TransportChild["TcpNetlayer"]):
    """A blocking TCP connection: the ``glowcap_tcp_*`` frame shuttle over one
    socket. Closed on release / context exit."""

    def __init__(self, raw, netlayer: TcpNetlayer):
        self._ffi = FfiHandle(
            raw, _release_connection, _shutdown_connection, label="TCP connection", parent=netlayer._ffi
        )
        self._reads = threading.Lock()
        self._writes = threading.Lock()
        self._attach(netlayer)

    def read_frame(self) -> bytes:
        """Block for one whole frame. Raises GlowcapError(ERR_CLOSED) on clean EOF."""
        with self._reads, self._ffi.lease() as raw:
            frame = _ManagedFrame()
            _check_tcp(_tcp_lib.glowcap_tcp_conn_read_frame(raw, ctypes.byref(frame), None, 0, None))
            return _copy_managed_frame(frame)

    def write_frame(self, frame: bytes) -> None:
        f, _borrowed = _borrowed_byte_frame(frame)
        with self._writes, self._ffi.lease() as raw:
            _check_tcp(_tcp_lib.glowcap_tcp_conn_write_frame(raw, ctypes.byref(f), None, 0, None))


class TcpListener(_TransportChild["TcpNetlayer"]):
    """A bound TCP listener. Closed on release / context exit."""

    def __init__(self, raw, netlayer: TcpNetlayer):
        self._ffi = FfiHandle(
            raw, _release_listener, _tcp_lib.glowcap_tcp_listener_shutdown, label="TCP listener", parent=netlayer._ffi
        )
        self._accepts = threading.Lock()
        self._attach(netlayer)

    def port(self) -> int:
        out = ctypes.c_uint16()
        with self._ffi.lease() as raw:
            _check_tcp(_tcp_lib.glowcap_tcp_listener_port(raw, ctypes.byref(out)))
        return out.value

    def readiness_fd(self) -> int:
        """Return the borrowed listening descriptor for reactor integration.

        The listener owns it. Callers must not close it or retain it after
        :meth:`close`.
        """
        out = ctypes.c_int32()
        with self._ffi.lease() as raw:
            _check_tcp(_tcp_lib.glowcap_tcp_listener_readiness_fd(raw, ctypes.byref(out)))
        return out.value

    def accept(
        self,
        codec: str = _DEFAULT_CODEC,
        max_frame_bytes: int = RAW_TRANSPORT_DEFAULT_FRAME_CAP,
        *,
        options: StreamOptions | None = None,
    ) -> TcpConnection:
        _c_uint("max_frame_bytes", max_frame_bytes, ctypes.c_size_t)
        raw_options, options_ptr = _stream_options_ptr(options)
        with self._accepts, self._ffi.lease() as raw:
            out = ctypes.c_void_p()
            _check_tcp(
                _tcp_lib.glowcap_tcp_accept(
                    raw, options_ptr, _codec_id(codec), max_frame_bytes, ctypes.byref(out), None, 0, None
                )
            )
            _ = raw_options
            return TcpConnection(out, self._netlayer)


class TcpNetlayer(_ChildRetiringNetlayer):
    """Owns the blocking-TCP I/O backend. Outlives the connections made from it.
    Released on :meth:`release` / context exit."""

    def __init__(self, config: Config = Config()):
        out = ctypes.c_void_p()
        raw_config = _TcpConfig(_stream_options(config.stream), _profile_bits(config.profiles))
        _check_tcp(_tcp_lib.glowcap_tcp_netlayer_new(ctypes.byref(raw_config), ctypes.byref(out)))
        self._ffi = FfiHandle(out, _release_netlayer, _tcp_lib.glowcap_tcp_netlayer_shutdown, label="TCP netlayer")
        # Children borrow this netlayer's pinned std.Io backend. A weak set
        # lets each child retain the owner without forming an ownership cycle;
        # explicit release still retires every child before the backend.
        self._init_children()

    def _transport_provider(self):
        """Borrow this runtime's provider package for the profiles its config named."""
        from ._ffi_driver import _TransportProvider

        package = _TransportProvider()
        with self._ffi.lease() as raw:
            _check_tcp(_tcp_lib.glowcap_tcp_transport_provider(raw, ctypes.byref(package)))
        return package

    def listen(self, host: str, port: int = 0) -> TcpListener:
        """Bind plain ``tcp``."""
        _c_uint("port", port, ctypes.c_uint16)
        buf, n = _str_buf(host)
        out = ctypes.c_void_p()
        with self._ffi.lease() as raw:
            _check_tcp(_tcp_lib.glowcap_tcp_listen(raw, ctypes.cast(buf, ctypes.c_void_p), n, port, ctypes.byref(out)))
            return TcpListener(out, self)

    def connect(
        self,
        host: str,
        port: int,
        codec: str = _DEFAULT_CODEC,
        max_frame_bytes: int = RAW_TRANSPORT_DEFAULT_FRAME_CAP,
        *,
        options: StreamOptions | None = None,
    ) -> TcpConnection:
        """Dial plain ``tcp``."""
        _c_uint("port", port, ctypes.c_uint16)
        _c_uint("max_frame_bytes", max_frame_bytes, ctypes.c_size_t)
        buf, n = _str_buf(host)
        out = ctypes.c_void_p()
        raw_options, options_ptr = _stream_options_ptr(options)
        with self._ffi.lease() as raw:
            _check_tcp(
                _tcp_lib.glowcap_tcp_connect(
                    raw,
                    ctypes.cast(buf, ctypes.c_void_p),
                    n,
                    port,
                    options_ptr,
                    _codec_id(codec),
                    max_frame_bytes,
                    ctypes.byref(out),
                    None,
                    0,
                    None,
                )
            )
            _ = raw_options
            return TcpConnection(out, self)


def provider(config: Config | None = None) -> Provider:
    """Build the configured FFI package for the profiles ``config`` names, ``noise-tcp`` alone by default."""
    selected = config if config is not None else Config()

    async def install(loop) -> None:
        netlayer = TcpNetlayer(selected)
        try:
            loop._install_provider(lambda register: register(netlayer._transport_provider()))
        except BaseException as primary:
            _rollback_failed_provider(primary, netlayer.release)
            raise
        netlayer._relinquish_provider_reference()

    return Provider(install)


def connector() -> Connector:
    """Build the explicit asyncio byte connector for clear TCP."""

    async def realize(host, locator, handshake_timeout_ms, _introducer, pending_dial):
        address, port = designator_host_port(locator.designator)
        channel = await _open_byte_channel(address, port)
        from ._session import Session

        return await Session.establish_dialed_locator(
            host, locator, channel, handshake_timeout_ms, verified_channel_key=None, pending_dial=pending_dial
        )

    return Connector((TRANSPORT_TCP,), realize)
