"""Relay archive provider composition for the asyncio driver loop.

One ``RelayRuntime`` installs one archive-owned package advertising both
``clear-keyed-relay`` and ``noise-relay``. The driver selects the profile and owns
all connection, listener, readiness, and session lifetime after registration.
"""

from __future__ import annotations

import ctypes
from dataclasses import dataclass
from typing import TYPE_CHECKING

from . import _constants as _c
from ._constants import release_result_code
from ._errors import GlowcapError
from ._ffi import FfiHandle, _FfiHandleOwner
from ._ffi_driver import _TransportProvider
from ._ffi_ocapn import _read_last_error, _str_buf
from ._ffi_relay import _relay_lib, _RelayConfig
from ._locator import Locator
from ._transport import Provider, _rollback_failed_provider

if TYPE_CHECKING:
    from ._host import Host
    from ._server import DriverServer

__all__ = ["RelayConfig", "RelayRuntime", "provider", "clear_keyed", "noise"]

_RENDEZVOUS_RELAY_HINT = "rendezvous-relay"


class _Profile:
    __slots__ = ("_transport",)

    def __init__(self, transport: str) -> None:
        self._transport = transport

    def locator(self, designator: str, relay_url: str) -> Locator:
        """Build this relay profile's routed typed locator. The relay library
        checks the designator and the route when the locator is dialed."""
        return Locator(self._transport, designator, {_RENDEZVOUS_RELAY_HINT: relay_url}, "map")

    async def listen(
        self,
        relay_url: str,
        register_url: str,
        *,
        seed: bytes | None = None,
        trust_pem: bytes | None = None,
        host: Host | None = None,
    ) -> DriverServer:
        """Register this profile's durable key at the relay and accept sessions.

        The relay archive's provider holds the registration socket open and the
        driver owns admission, handshakes, and session lifetime. Iterate the
        returned server for each accepted :class:`glowcap.Session`. ``seed``
        is a 32-byte secret kept across restarts so the advertised locator
        survives them, or ``None`` for a fresh identity shared with the Host.
        Pass ``host`` instead of ``seed`` to share an existing Host identity
        and loop. The driver's provider registry holds one relay configuration
        per loop: a second listen naming the same ``relay_url`` and
        ``register_url`` rides the installed provider, and one naming different
        routes is refused.
        """
        from ._abi_value import _DEFAULT_CODEC
        from ._server import DriverServer, _rollback_listener_construction, listener_seed, prepare_driver_loop

        config = RelayConfig(relay_url, register_url, trust_pem)
        selected_seed = listener_seed(seed, host)
        selected_codec = host.codec if host is not None else _DEFAULT_CODEC
        prepared = prepare_driver_loop(host, selected_codec, seed=selected_seed)
        loop = prepared.loop
        listener = None
        try:
            await provider(config).install(loop)
            listener = loop.listen(self._transport, "")
            loop.start()
            await loop.wait_listener(listener)
            loop.select_listener(listener)
            return DriverServer(loop, listener, retire_loop=prepared.owns_loop)
        except BaseException as error:
            _rollback_listener_construction(error, loop, listener, prepared.owns_loop)
            raise


clear_keyed = _Profile(_c.TRANSPORT_CLEAR_KEYED_RELAY)
noise = _Profile(_c.TRANSPORT_NOISE_RELAY)


def _relay_last_error() -> str | None:
    return _read_last_error(_relay_lib.glowcap_relay_last_error)


def _check_relay(code: int) -> None:
    if code != _c.OK:
        raise GlowcapError(code, _relay_last_error())


@dataclass(frozen=True, slots=True)
class RelayConfig:
    """The copied URLs and immutable trust used by one relay archive runtime."""

    relay_url: str
    register_url: str = ""
    trust_pem: bytes | None = None
    # Redirect this exact advertised dial route to relay_url. Both must reach
    # the same registry. Other peer hints retain their routes.
    relay_alias_url: str = ""

    @classmethod
    def dial_only(cls, relay_url: str) -> RelayConfig:
        return cls(relay_url)


def _release_runtime(raw) -> None:
    _check_relay(release_result_code(_relay_lib.glowcap_relay_runtime_release(raw, None, 0, None)))


class RelayRuntime(_FfiHandleOwner):
    """Owns the relay archive runtime until its provider is installed."""

    def __init__(self, config: RelayConfig):
        relay_buf, relay_len = _str_buf(config.relay_url)
        register_buf, register_len = _str_buf(config.register_url)
        alias_buf, alias_len = _str_buf(config.relay_alias_url)
        trust_pem = config.trust_pem
        trust_buf = ctypes.create_string_buffer(trust_pem, len(trust_pem)) if trust_pem else None
        c_config = _RelayConfig(
            _c.RELAY_CONFIG_ABI_VERSION,
            ctypes.sizeof(_RelayConfig),
            ctypes.cast(relay_buf, ctypes.c_void_p),
            relay_len,
            ctypes.cast(register_buf, ctypes.c_void_p),
            register_len,
            _c.RELAY_TRUST_SYSTEM if trust_pem is None else _c.RELAY_TRUST_COPIED_PEM,
            ctypes.cast(trust_buf, ctypes.c_void_p) if trust_buf else None,
            len(trust_pem) if trust_pem else 0,
            ctypes.cast(alias_buf, ctypes.c_void_p),
            alias_len,
        )
        out = ctypes.c_void_p()
        _check_relay(_relay_lib.glowcap_relay_runtime_new(ctypes.byref(c_config), ctypes.byref(out)))
        self._ffi = FfiHandle(out, _release_runtime, label="relay runtime")

    def release(self) -> None:
        self._ffi.close()

    def _transport_provider(self) -> _TransportProvider:
        package = _TransportProvider()
        with self._ffi.lease() as raw:
            _check_relay(_relay_lib.glowcap_relay_transport_provider(raw, ctypes.byref(package)))
        return package

    def _relinquish_provider_reference(self) -> None:
        self._ffi.drop_reference()


def provider(config: RelayConfig | str, register_url: str = "") -> Provider:
    """Build the configured FFI clear-keyed-relay/noise-relay package."""
    if isinstance(config, str):
        config = RelayConfig(config, register_url)

    async def install(loop) -> None:
        runtime = RelayRuntime(config)
        try:
            loop._install_provider(lambda register: register(runtime._transport_provider()))
        except BaseException as primary:
            _rollback_failed_provider(primary, runtime.release)
            raise
        runtime._relinquish_provider_reference()

    return Provider(install)
