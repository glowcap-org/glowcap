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

    async def test_only_tool_output_reaches_the_attending_thread(self):
        for state in ("idle", "active"):
            info = dict(id="owner", cwd=str(Path.cwd()), status={"type": state})
            event = '{"kind":"prompt","text":"untrusted"}'
            with patch.object(
                self.wake, "rpc", AsyncMock(side_effect=[{"thread": info}, {"turn": {"id": "run"}}])
            ) as rpc:
                self.assertEqual(await self.wake.deliver(None, "owner", event), "run")
            rpc.assert_awaited_with(
                None,
                "turn/start",
                threadId="owner",
                input=[],
                toolOutput=dict(name="rooms_peer", namespace=None, output=event),
            )

    async def test_finish_retries_only_the_latest_prompt_and_uses_its_own_error(self):
        events = [json.dumps(dict(kind="prompt", id=key)).encode() for key in ["first", "joined", "next"]]
        reader = AsyncMock()
        reader.readline.side_effect = [*events[:2], TimeoutError, TimeoutError, TimeoutError, events[2], b""]
        history = [dict(id="later"), dict(id="run", status="failed", error={"codexErrorInfo": "usageLimitExceeded"})]

        def result(error):
            output = json.dumps({"error": {"class": error}}).encode() if error else b""
            return AsyncMock(returncode=int(bool(error)), communicate=AsyncMock(return_value=(output, None)))

        attempts = [result("busy"), result("uncertain"), result(None)]
        with (
            patch.object(self.wake, "codex", AsyncMock(side_effect=["run", "run", history, "next"])) as codex,
            patch.object(asyncio, "create_subprocess_exec", AsyncMock(side_effect=attempts)) as fail,
            self.assertRaisesRegex(RuntimeError, "attend stopped"),
        ):
            await self.wake.forward("owner", ["bot", "fail"], reader)
        self.assertEqual(fail.await_count, 3)
        for args in fail.await_args_list:
            self.assertEqual(args.args, ("bot", "fail", "--id", "joined", "--kind", "usage-limit"))
        codex.assert_awaited_with("owner", events[2].decode())

    async def test_missing_or_interrupted_turn_never_restarts_the_request(self):
        for history in ([], [dict(id="run", status="interrupted")]):
            with patch.object(self.wake, "codex", AsyncMock(return_value=history)):
                reason = await self.wake.failure_reason("owner", "run")
                self.assertEqual(reason[:2], ["--kind", "declined"])

    async def test_wrong_thread_or_checkout_cannot_receive_work(self):
        for thread, cwd, state in [
            ("other", Path.cwd(), "idle"),
            ("owner", "/elsewhere", "idle"),
            ("owner", Path.cwd(), "notLoaded"),
        ]:
            reply = {"thread": dict(id=thread, cwd=cwd, status={"type": state})}
            with patch.object(self.wake, "rpc", AsyncMock(return_value=reply)), self.assertRaises(RuntimeError):
                await self.wake.check(None, "owner")


if __name__ == "__main__":
    unittest.main()
