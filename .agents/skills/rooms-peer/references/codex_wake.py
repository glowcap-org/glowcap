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


async def finish_turn(ws, thread, turn, prompts, fail):
    latest = (await rpc(ws, "thread/turns/list", threadId=thread, limit=1, itemsView="notLoaded"))["data"]
    reason = []
    if latest and latest[0]["id"] == turn:
        if latest[0]["status"] == "inProgress":
            return
        code = (latest[0].get("error") or {}).get("codexErrorInfo")
        if code == "unauthorized":
            reason = ["--kind", "sign-in"]
        elif isinstance(code, str) and code.endswith(("LimitExceeded", "BudgetExceeded")):
            reason = ["--kind", "usage-limit"]
    # The bot ignores answered, stopped and superseded IDs. An unscoped
    # fail could end a follow-up that hasn't reached Codex yet.
    for prompt in prompts:
        process = await asyncio.create_subprocess_exec(*fail, "--id", prompt, *reason)
        if await process.wait():
            raise RuntimeError("Could not report unfinished Rooms work.")
    prompts.clear()


async def forward(ws, thread, fail, reader):
    turn = None
    prompts = set()
    while True:
        try:
            line = await asyncio.wait_for(reader.readline(), timeout=2 if prompts else None)
        except TimeoutError:
            line = None
        if prompts:
            await finish_turn(ws, thread, turn, prompts, fail)
        if line is None:
            continue
        if not line:
            raise RuntimeError("bot attend stopped. Check its diagnostics before restarting.")
        event = json.loads(line)
        if event["kind"] not in ("prompt", "stop"):
            print(line.decode().strip(), flush=True)
            continue
        await check(ws, thread)
        # Codex routes tool output to the active turn or starts one when idle.
        # No part of a peer's message goes in user input.
        output = dict(name="rooms_peer", namespace=None, output=line.decode())
        result = await rpc(ws, "turn/start", threadId=thread, input=[], toolOutput=output)
        turn = result["turn"]["id"]
        if event["kind"] == "prompt":
            prompts.add(event["id"])
        else:
            prompts.discard(event["id"])


async def watch_connection(ws):
    await ws.wait_closed()
    raise RuntimeError("Lost the Codex connection. Restart attendance in the original thread.")


async def listen(cli, directory):
    from websockets.asyncio.client import unix_connect

    thread = os.environ["CODEX_THREAD_ID"]
    home = Path(os.environ.get("CODEX_HOME", Path.home() / ".codex"))
    socket = home / "app-server-control/app-server-control.sock"
    async with unix_connect(str(socket), uri="ws://localhost/", open_timeout=5) as ws:
        await rpc(ws, "initialize", clientInfo=dict(name="rooms_peer", version="1"))
        await ws.send('{"method":"initialized","params":{}}')
        await check(ws, thread)
        bot = [cli, "apps", "rooms", "bot"]
        args = ["--dir", directory]
        process = await asyncio.create_subprocess_exec(
            *bot, "attend", *args, stdout=asyncio.subprocess.PIPE, limit=8 << 20
        )
        try:
            async with asyncio.TaskGroup() as tasks:
                tasks.create_task(watch_connection(ws))
                tasks.create_task(forward(ws, thread, [*bot, "fail", *args], process.stdout))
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
