"""Failure reporting at the Host byte pump boundary."""

from __future__ import annotations

import asyncio
import unittest
from unittest.mock import patch

from glowcap import GlowcapError, Host, _pump
from glowcap import _constants as _abi
from held_channel import accept, dial, held_pair, retire, turns
from scenarios.transport_ends import raised, with_pair


class TransportReportTest(unittest.TestCase):
    """What the Host is told when a session's transport ends."""

    def _end(self, body) -> None:
        async def run() -> None:
            server, client = Host(), Host()
            client.publish("notes", lambda _verb, _args: None)
            ends = held_pair()
            accepted, dialed = await asyncio.gather(accept(server, ends[0]), dial(client, ends[1]))
            pending: list[asyncio.Future] = [accepted.serve(), dialed.serve()]
            try:
                target = await asyncio.wait_for(accepted.fetch("notes"), 3)
                await turns()
                await body(accepted, target)
            finally:
                await retire((server, client), ends, pending)

        asyncio.run(run())

    def test_take_refusals_preserve_call_errors_and_recheck_a_clean_end_once(self) -> None:
        async def body(accepted, _target) -> None:
            with patch.object(_pump._host, "glowcap_host_session_take_outbound", side_effect=answers) as take:
                if expected is None:
                    await _pump.flush_outbound(accepted)
                    self.assertEqual(accepted.terminal_failures, ())
                else:
                    with self.assertRaises(GlowcapError) as failed:
                        await _pump.flush_outbound(accepted)
                    self.assertEqual(failed.exception.code, expected)
                    self.assertEqual(accepted.terminal_failures, (failed.exception,))
                self.assertEqual(take.call_count, len(answers))

        for answers, expected in (
            ([_abi.ERR_BUFFER_TOO_SMALL], _abi.ERR_BUFFER_TOO_SMALL),
            ([_abi.ERR_CLOSED, _abi.WOULD_BLOCK], None),
            ([_abi.ERR_CLOSED, _abi.ERR_CLOSED], _abi.ERR_CLOSED),
        ):
            with self.subTest(answers=answers):
                self._end(body)

    def test_a_taken_frame_that_cannot_be_copied_counts_as_unwritten(self) -> None:
        async def body(accepted, target) -> None:
            lost = MemoryError("no room for the frame")
            with patch.object(_pump, "_copy_managed_frame", side_effect=lost):
                await accepted.tell(target, "last", [])
                with self.assertRaises(MemoryError) as raised:
                    await asyncio.wait_for(accepted.serve(), 3)
            self.assertIs(raised.exception, lost)
            (verdict,) = getattr(lost, "secondary", ())
            self.assertIn("QueuedOutputDiscarded", str(verdict))

        self._end(body)

    def test_a_refused_report_is_made_again_at_release(self) -> None:
        async def body(accepted, _target) -> None:
            report = _pump._host.glowcap_host_session_transport_closed
            raw = accepted.raw
            answers: list[int] = []

            def refuse_once(*args) -> int:
                if args[0] is not raw:
                    return report(*args)
                answers.append(report(*args) if answers else _abi.ERR_INVALID_ARGUMENT)
                return answers[-1]

            with patch.object(_pump._host, "glowcap_host_session_transport_closed", refuse_once):
                accepted.transport.inbound.put_nowait(None)
                with self.assertRaises(GlowcapError) as raised:
                    await asyncio.wait_for(accepted.serve(), 3)
            self.assertEqual(raised.exception.code, _abi.ERR_INVALID_ARGUMENT)
            self.assertEqual(answers, [_abi.ERR_INVALID_ARGUMENT, _abi.OK])

        self._end(body)

    def test_feed_diagnostic_survives_release(self) -> None:
        async def body(accepted, _dialed, end) -> None:
            slot = GlowcapError(_abi.ERR_INVALID_ARGUMENT, "feed refused")
            original = slot

            def drain():
                nonlocal slot
                slot = GlowcapError(_abi.ERR_INVALID_ARGUMENT, "later release")

            with (
                patch.object(_pump._host, "glowcap_host_session_feed_bytes", return_value=_abi.ERR_INVALID_ARGUMENT),
                patch.object(_pump, "_host_error", lambda code: slot),
                patch.object(accepted.host, "drain_parked_releases", drain),
            ):
                end.inbound.put_nowait(b"input")
                self.assertIs(await raised(accepted.serve()), original)

        asyncio.run(with_pair(body))


if __name__ == "__main__":
    unittest.main()
