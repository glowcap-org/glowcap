"""infrastructure-check: Rooms journey deadlines and failure diagnostics."""

import asyncio
import importlib.util
import io
import json
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr
from pathlib import Path
from unittest.mock import AsyncMock, patch

import rooms_peer


class RoomsPeerTest(unittest.TestCase):
    def test_success_reports_insufficient_deadline_headroom(self):
        for elapsed, warning in ((4, False), (5, True), (6.75, True)):
            with self.subTest(elapsed=elapsed), redirect_stderr(io.StringIO()) as output:
                with (
                    patch.object(rooms_peer.time, "monotonic", side_effect=[0, elapsed]),
                    patch.object(
                        rooms_peer.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, '{"ok":true}', "")
                    ),
                ):
                    self.assertEqual(rooms_peer.cli(Path("peer"), "status", timeout=10), {"ok": True})
                self.assertEqual("2x slower" in output.getvalue(), warning)

    def test_timeout_preserves_partial_evidence_without_retry(self):
        failure = subprocess.TimeoutExpired("fixture", 10, output=b"partial reply", stderr=b"peer error")
        with (
            redirect_stderr(io.StringIO()) as output,
            patch.object(rooms_peer.subprocess, "run", side_effect=failure) as run,
        ):
            with self.assertRaises(subprocess.TimeoutExpired):
                rooms_peer.cli(Path("peer"), "status", timeout=10)
        run.assert_called_once()
        self.assertIn("partial reply", output.getvalue())
        self.assertIn("peer error", output.getvalue())

    def test_inbox_without_name_is_not_complete_registration(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "peer-options.json").write_text("{}")
            (root / "control.sock").touch()
            for name, registered in ((None, False), ("name-key", True)):
                status = {"workspace": {"directories": [{"name": name, "inbox": "inbox-key"}]}}
                reply = subprocess.CompletedProcess([], 0, json.dumps(status), "")
                with (
                    redirect_stderr(io.StringIO()) as output,
                    patch.object(rooms_peer.subprocess, "run", return_value=reply),
                ):
                    rooms_peer.failure_logs(root)
                evidence = json.loads(output.getvalue().splitlines()[-1])
                self.assertEqual(evidence["directories"][0]["registered"], registered)


class WakeTest(unittest.IsolatedAsyncioTestCase):
    """Exercise the packaged skill contract without a user daemon or a model."""

    def setUp(self):
        adapter = rooms_peer.ROOT / ".agents/skills/rooms-peer/references/codex_wake.py"
        spec = importlib.util.spec_from_file_location("codex_wake", adapter)
        assert spec and spec.loader
        self.wake = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.wake)

    async def test_disconnect_preserves_input_and_second_listener_cannot_unlink_first(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "wake.sock"
            inbox = self.wake.Inbox()
            inbox.append(b"first\n")
            with self.wake.own_socket(path):
                async with await asyncio.start_unix_server(inbox.deliver, path):
                    with self.assertRaises(BlockingIOError), self.wake.own_socket(path):
                        self.fail("second listener acquired the socket")
                    for ack in [False, True]:
                        reader, writer = await asyncio.open_unix_connection(path)
                        self.assertEqual(await reader.read(), b"first\n")
                        if ack:
                            inbox.append(b"next\n")
                            writer.write(b"+")
                            await writer.drain()
                        writer.close()
                        await writer.wait_closed()
                    reader, writer = await asyncio.open_unix_connection(path)
                    self.assertEqual(await reader.read(), b"next\n")
                    writer.close()
                    await writer.wait_closed()

    async def test_wake_keeps_room_data_out_of_codex_input_and_targets_the_same_turn(self):
        inbox = self.wake.Inbox()
        inbox.append(b"private message\n")
        inbox.append(b"and another\n")
        calls = []

        async def request(ws, method, params):
            calls.append((method, params))
            self.assertNotIn("private", str(params))
            self.assertEqual(params["threadId"], "owner")
            if method == "turn/start":
                inbox.data.clear()
                inbox.deliveries += 1
                inbox.append(b"private follow-up\n")
                return {"turn": {"id": "original"}}
            if method == "thread/turns/list":
                self.assertEqual(params["itemsView"], "notLoaded")
                return {"data": [{"id": "original", "status": "inProgress"}]}
            self.assertEqual(params["expectedTurnId"], "original")
            raise EOFError

        with (
            patch.object(self.wake, "check", AsyncMock(side_effect=["idle", "active"])),
            patch.object(self.wake, "rpc", request),
            self.assertRaises(EOFError),
        ):
            await self.wake.wake(None, "owner", Path.cwd(), inbox, [], Path("bot/socket"))
        self.assertEqual([method for method, _ in calls], ["turn/start", "thread/turns/list", "turn/steer"])
        self.assertEqual(calls[0][1]["input"], calls[2][1]["input"])

    async def test_wrong_thread_or_checkout_cannot_receive_or_start_work(self):
        for replies in [[{"data": ["other"]}], [{"data": ["owner"]}, {"thread": {"id": "owner", "cwd": "/elsewhere"}}]]:
            with patch.object(self.wake, "rpc", AsyncMock(side_effect=replies)), self.assertRaises(RuntimeError):
                await self.wake.check(None, "owner", Path.cwd())

    async def test_busy_thread_gets_one_notice_and_cleanup_only_after_completion(self):
        inbox = self.wake.Inbox()
        inbox.append(b"first")
        calls = []

        async def request(ws, method, params):
            calls.append(method)
            if method == "thread/turns/list":
                return {"data": [{"id": "busy", "status": "inProgress"}]}
            self.assertEqual(params["expectedTurnId"], "busy")
            inbox.append(b"second")
            inbox.data.clear()
            inbox.deliveries += 1

        with (
            patch.object(self.wake, "check", AsyncMock(side_effect=["active", "idle"])),
            patch.object(self.wake, "rpc", request),
            patch.object(asyncio, "create_subprocess_exec", AsyncMock(side_effect=EOFError)) as finish,
            self.assertRaises(EOFError),
        ):
            await self.wake.wake(None, "owner", Path.cwd(), inbox, ["bot"], Path("bot/socket"))
        self.assertEqual(calls, ["thread/turns/list", "turn/steer"])
        finish.assert_awaited_once_with("bot", "fail", "--dir", "bot")

    async def test_no_repeated_wakes_if_the_agent_did_not_read(self):
        inbox = self.wake.Inbox()
        inbox.append(b"request")

        async def start(*args):
            inbox.append(b"stop")
            return {"turn": {"id": "original"}}

        with (
            patch.object(self.wake, "check", AsyncMock(return_value="idle")),
            patch.object(self.wake, "rpc", AsyncMock(side_effect=start)) as rpc,
            self.assertRaisesRegex(RuntimeError, "did not read"),
        ):
            await self.wake.wake(None, "owner", Path.cwd(), inbox, [], Path("bot/socket"))
        rpc.assert_awaited_once()


if __name__ == "__main__":
    unittest.main()
