"""The iroh byte connector: its endpoint opens with the caller's whole configuration."""

from __future__ import annotations

import asyncio
import unittest
from types import SimpleNamespace
from unittest import mock

from glowcap import _iroh_async
from glowcap._iroh_endpoint import IrohConfig, IrohNetlayer, Reachability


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


if __name__ == "__main__":
    unittest.main()
