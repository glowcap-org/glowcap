# /// script
# requires-python = ">=3.11"
# dependencies = ["websockets==17.4"]
# ///
"""rooms-peer for a loaded local Codex thread. Run from that thread's cwd."""

import argparse
import asyncio
import json
import os
from pathlib import Path


async def rpc(ws, method, **params):
    # Only one request in flight. Never replay an uncertain delivery.
    async with asyncio.timeout(10):
        await ws.send(json.dumps(dict(id=1, method=method, params=params)))
        while True:
            reply = json.loads(await ws.recv())
            if reply.get("id") == 1 and "method" not in reply:
                if "error" in reply:
                    raise RuntimeError(f"Codex refused {method} ({reply['error']['code']})")
                return reply["result"]


async def check(ws, thread):
    info = (await rpc(ws, "thread/read", threadId=thread, includeTurns=False))["thread"]
    if (
        info["id"] != thread
        or Path(info["cwd"]).resolve() != Path.cwd()
        or info["status"]["type"] not in ("idle", "active")
    ):
        raise RuntimeError("Run from the original directory with the attending Codex thread still open.")


async def deliver(ws, thread, event):
    await check(ws, thread)
    if event is not None:
        # Codex routes tool output to an active turn or starts one when idle.
        output = dict(name="rooms_peer", namespace=None, output=event)
        result = await rpc(ws, "turn/start", threadId=thread, input=[], toolOutput=output)
        return result["turn"]["id"]


async def codex(thread, event=None, *, status=False):
    from websockets.asyncio.client import unix_connect

    # No idle subscription or history reader. A local connection lasts one
    # exchange, so an idle daemon disconnect cannot retire attendance.
    home = Path(os.environ.get("CODEX_HOME", Path.home() / ".codex"))
    socket = home / "app-server-control/app-server-control.sock"
    async with unix_connect(str(socket), uri="ws://localhost/", open_timeout=5) as ws:
        await rpc(ws, "initialize", clientInfo=dict(name="rooms_peer", version="1"))
        await ws.send('{"method":"initialized","params":{}}')
        if status:
            result = await rpc(ws, "thread/turns/list", threadId=thread, limit=8, itemsView="notLoaded")
            return result["data"]
        return await deliver(ws, thread, event)


async def failure_reason(thread, turn):
    recent = await codex(thread, status=True)
    current = next((row for row in recent if row["id"] == turn), None)
    if current is None:
        # The missing turn may have been interrupted. Never replay it.
        return ["--kind", "declined", "--text", "Codex no longer reports this turn in recent history."]
    if current["status"] == "inProgress":
        return None
    reason = []
    code = (current.get("error") or {}).get("codexErrorInfo")
    if code == "unauthorized":
        reason = ["--kind", "sign-in"]
    elif isinstance(code, str) and code.endswith(("LimitExceeded", "BudgetExceeded")):
        reason = ["--kind", "usage-limit"]
    elif current["status"] == "interrupted":
        reason = ["--kind", "declined", "--text", "Codex was interrupted. Do not restart the request."]
    return reason


async def settle(thread, pending, fail):
    turn, prompt, reason = pending
    if reason is None:
        reason = await failure_reason(thread, turn)
        if reason is None:
            return pending
    # Retrying this exact ID cannot fail its successor, even on lost replies.
    process = await asyncio.create_subprocess_exec(*fail, "--id", prompt, *reason, stdout=asyncio.subprocess.PIPE)
    output, _ = await process.communicate()
    if process.returncode:
        if output and json.loads(output)["error"]["class"] in ("busy", "uncertain"):
            return turn, prompt, reason
        raise RuntimeError("Unable to settle the Rooms prompt. Check bot fail diagnostics.")
    return None


async def forward(thread, fail, reader):
    # External agents share one execution slot. Only the latest prompt in
    # that slot can still be answered or failed.
    pending = None
    while True:
        try:
            line = await asyncio.wait_for(reader.readline(), timeout=2 if pending else None)
        except TimeoutError:
            pending = await settle(thread, pending, fail)
            continue
        if not line:
            raise RuntimeError("bot attend stopped. Check its diagnostics before restarting.")
        event = json.loads(line)
        if event["kind"] not in ("prompt", "stop"):
            print(line.decode().strip(), flush=True)
            continue
        turn = await codex(thread, line.decode())
        if event["kind"] == "prompt":
            pending = (turn, event["id"], None)
        elif pending and event["id"] == pending[1]:
            pending = None


async def listen(cli, directory):
    thread = os.environ["CODEX_THREAD_ID"]
    await codex(thread)
    bot = [cli, "apps", "rooms", "bot"]
    args = ["--dir", directory]
    process = await asyncio.create_subprocess_exec(*bot, "attend", *args, stdout=asyncio.subprocess.PIPE, limit=8 << 20)
    try:
        await forward(thread, [*bot, "fail", *args], process.stdout)
    finally:
        if process.returncode is None:
            process.terminate()
            await process.wait()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--glowcap", default="glowcap")
    parser.add_argument("--dir", required=True)
    args = parser.parse_args()
    if not os.environ.get("CODEX_THREAD_ID"):
        parser.error("Start from the attending Codex thread. CODEX_THREAD_ID is missing.")
    os.umask(0o077)
    asyncio.run(listen(args.glowcap, args.dir))
