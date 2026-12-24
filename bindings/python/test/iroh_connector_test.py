"""The iroh byte connector: its endpoint opens with the caller's whole configuration."""

from __future__ import annotations

import asyncio
import threading
import unittest
from types import SimpleNamespace
from unittest import mock

from glowcap import _iroh_async, _iroh_endpoint
from glowcap._iroh_endpoint import IrohConfig, IrohConnection, IrohNetlayer, Reachability


def _write_handle(value: int, out) -> int:
    out._obj.value = value
    return 0


class IrohConnectorTests(unittest.TestCase):
    def test_endpoint_opens_with_every_configured_setting(self) -> None:
        configured = IrohConfig(Reachability.DIRECT, connect_timeout_ms=1234, idle_timeout_ms=5678, worker_threads=2)
        opened: list[IrohConfig] = []

        async def refuse(config: IrohConfig) -> IrohNetlayer:
            opened.append(config)
            raise ConnectionRefusedError

        locator = SimpleNamespace(designator="ab" * 32, hints={})
        connector = _iroh_async.connector(configured)
        with mock.patch.object(IrohNetlayer, "open", refuse), self.assertRaises(ConnectionRefusedError):
            asyncio.run(connector.realize(None, locator, None, None, None))
        self.assertEqual(opened, [configured])

    def test_a_close_waits_for_the_connection_being_claimed(self) -> None:
        for claim in (IrohNetlayer.try_accept, lambda netlayer: netlayer.finish_connect(7)):
            with self.subTest(claim=claim):
                self._close_during(claim)

    def _close_during(self, claim) -> None:
        released: list[str] = []
        shutting_down = threading.Event()

        def release_netlayer(*_args) -> int:
            released.append("netlayer")
            return 0

        library = SimpleNamespace(
            glowcap_iroh_netlayer_new=lambda _seed, _len, _config, out, *_error: _write_handle(1, out),
            glowcap_iroh_netlayer_close=lambda _raw: shutting_down.set(),
            glowcap_iroh_netlayer_release=release_netlayer,
            glowcap_iroh_netlayer_try_accept=lambda _raw, out: _write_handle(2, out),
            glowcap_iroh_netlayer_finish_connect=lambda _raw, _request, out: _write_handle(2, out),
            glowcap_iroh_conn_release=lambda _raw: released.append("connection"),
        )
        closers: list[threading.Thread] = []

        def adopt_during_close(raw, netlayer) -> IrohConnection:
            closer = threading.Thread(target=netlayer._release_blocking)
            closers.append(closer)
            closer.start()
            self.assertTrue(shutting_down.wait(5))
            # A close that does not wait for the claim ends within this join.
            closer.join(0.1)
            self.assertEqual(released, [], "the netlayer was released under a connection being claimed")
            return IrohConnection(raw, netlayer)

        with (
            mock.patch.object(_iroh_endpoint, "_iroh", lambda: library),
            mock.patch.object(_iroh_endpoint, "IrohConnection", adopt_during_close),
        ):
            netlayer = asyncio.run(IrohNetlayer.open(IrohConfig(Reachability.DIRECT)))
            with self.assertRaisesRegex(RuntimeError, "iroh netlayer is closed"):
                claim(netlayer)
            closers[0].join(5)
        self.assertEqual(released, ["connection", "netlayer"])


if __name__ == "__main__":
    unittest.main()
