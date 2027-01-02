"""Typed projection of the FFI carrier failure location."""

from __future__ import annotations

from dataclasses import dataclass
from enum import Enum

from . import _constants as _c
from ._constants import (
    CARRIER_DETAIL_ENGINE_CODE,
    CARRIER_DETAIL_PEER_ALERT,
    CARRIER_PHASE_NONE,
    invalid_carrier_detail,
)
from ._errors import GlowcapError


class CarrierPhase(Enum):
    RESOLVE = "resolve"
    CONNECT = "connect"
    SECURE_HANDSHAKE = "secure_handshake"
    WEBSOCKET_UPGRADE = "websocket_upgrade"
    REGISTRATION = "registration"
    RECEIVE = "receive"
    TRANSMIT = "transmit"
    SHUTDOWN = "shutdown"


@dataclass(frozen=True)
class CarrierFailure:
    phase: CarrierPhase
    verification_flags: int = 0
    peer_alert: int | None = None
    engine_code: int | None = None


_PHASES = {
    _c.CARRIER_PHASE_RESOLVE: CarrierPhase.RESOLVE,
    _c.CARRIER_PHASE_CONNECT: CarrierPhase.CONNECT,
    _c.CARRIER_PHASE_SECURE_HANDSHAKE: CarrierPhase.SECURE_HANDSHAKE,
    _c.CARRIER_PHASE_WEBSOCKET_UPGRADE: CarrierPhase.WEBSOCKET_UPGRADE,
    _c.CARRIER_PHASE_REGISTRATION: CarrierPhase.REGISTRATION,
    _c.CARRIER_PHASE_RECEIVE: CarrierPhase.RECEIVE,
    _c.CARRIER_PHASE_TRANSMIT: CarrierPhase.TRANSMIT,
    _c.CARRIER_PHASE_SHUTDOWN: CarrierPhase.SHUTDOWN,
}


def _decode(
    phase: int, detail_flags: int, verification_flags: int, peer_alert: int, engine_code: int
) -> CarrierFailure | None:
    if phase == CARRIER_PHASE_NONE:
        if detail_flags == verification_flags == peer_alert == engine_code == 0:
            return None
        raise _invalid("carrier detail without a carrier phase")
    try:
        decoded = _PHASES[phase]
    except KeyError:
        raise _invalid(f"unknown carrier phase {phase}") from None
    if invalid_carrier_detail(detail_flags, peer_alert, engine_code):
        raise _invalid("inconsistent carrier failure detail")
    return CarrierFailure(
        decoded,
        verification_flags,
        peer_alert if detail_flags & CARRIER_DETAIL_PEER_ALERT else None,
        engine_code if detail_flags & CARRIER_DETAIL_ENGINE_CODE else None,
    )


def _invalid(detail: str) -> GlowcapError:
    return GlowcapError(_c.ERR_INTERNAL, f"driver returned {detail}")
