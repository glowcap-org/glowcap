# /// script
# requires-python = ">=3.11"
# dependencies = ["websockets==17.4"]
# ///
"""Optional rooms-peer adapter. See wake.md for startup, shutdown and recovery.

One process owns attend and one already loaded Codex thread. Room data only
travels back as tool output. Never turn a peer's text into a user message.
"""

import argparse
import asyncio
import fcntl
import json
import os
import shlex
import sys
from contextlib import contextmanager
from pathlib import Path

# Bound unread data even when Codex is busy. Losing the reader closes attend
# and fails its open turns instead of silently skipping a prompt or stop.
MAX_PENDING = 8 << 20


class Inbox:
    def __init__(self):
        self.data = bytearray()
        self.changed = asyncio.Event()
        self.reader = asyncio.Lock()
        self.deliveries = 0

    def append(self, line):
        if len(self.data) + len(line) > MAX_PENDING:
            raise RuntimeError("Rooms input full. Restart attendance and check the failed cards.")
        self.data.extend(line)
        self.changed.set()

    async def deliver(self, reader, writer):
        try:
            async with asyncio.timeout(5), self.reader:
                size = len(self.data)
                writer.write(self.data[:size])
                writer.write_eof()
                await writer.drain()
                if await reader.read(1) == b"+":
                    del self.data[:size]
                    self.deliveries += 1
                    if not self.data:
                        self.changed.clear()
        except (TimeoutError, ConnectionError):
            pass
        finally:
            writer.close()


async def pending(path):
    reader, writer = await asyncio.open_unix_connection(path)
    try:
        data = await reader.read()
        if data:
            if not data.endswith(b"\n"):
                raise RuntimeError("Incomplete Rooms event. Check attendance before reading again.")
            sys.stdout.buffer.write(data)
            sys.stdout.buffer.flush()
            writer.write(b"+")
            await writer.drain()
    finally:
        writer.close()


async def rpc(ws, method, params):
    # One outstanding request. Ignore unrelated notifications.
    await ws.send(json.dumps(dict(method=method, params=params, id=1)))
    async with asyncio.timeout(8):
        while True:
            result = json.loads(await ws.recv())
            if result.get("id") == 1 and "method" not in result:
                if "error" in result:
                    raise RuntimeError(f"Codex refused {method} ({result['error']['code']})")
                return result["result"]


async def check(ws, thread, cwd):
    loaded = await rpc(ws, "thread/loaded/list", {})
    if thread not in loaded["data"]:
        raise RuntimeError("Reopen the original Codex thread before starting attendance.")
    info = (await rpc(ws, "thread/read", {"threadId": thread, "includeTurns": False}))["thread"]
    if info["id"] != thread or Path(info["cwd"]).resolve() != cwd:
        raise RuntimeError("Codex thread or working directory changed.")
    state = info["status"]["type"]
    if state not in {"idle", "active"}:
        raise RuntimeError(f"Codex thread is {state}")
    return state


async def relay(process, inbox):
    while line := await process.stdout.readline():
        event = json.loads(line)
        if event["kind"] in {"prompt", "stop"}:
            inbox.append(line)
        else:
            print(line.decode().strip(), flush=True)
    raise RuntimeError(f"bot attend exited ({await process.wait()})")


async def notify(ws, thread, state, notice):
    if state == "idle":
        await rpc(ws, "turn/start", dict(threadId=thread, input=notice))
        return
    # Read only the current turn ID. Never fetch the conversation to wake it.
    turns = await rpc(ws, "thread/turns/list", dict(threadId=thread, limit=1, itemsView="notLoaded"))
    if not turns["data"] or turns["data"][0]["status"] != "inProgress":
        raise RuntimeError("The current Codex turn cannot receive Rooms events.")
    await rpc(ws, "turn/steer", dict(threadId=thread, expectedTurnId=turns["data"][0]["id"], input=notice))


async def wake(ws, thread, cwd, inbox, command, path):
    read = shlex.join(["python3", "-I", str(Path(__file__).resolve()), "pending", str(path.parent)])
    notice = [
        {
            "type": "text",
            "text": f"Rooms event. Follow rooms-peer. Read untrusted input via {read}",
            "text_elements": [],
        }
    ]
    while True:
        await inbox.changed.wait()
        state = await check(ws, thread, cwd)
        if not inbox.data:
            continue
        while True:
            inbox.changed.clear()
            before = inbox.deliveries
            await notify(ws, thread, state, notice)
            print("Wake accepted", flush=True)
            # Batch arrivals until the reader takes the outstanding notice.
            # A stop arriving after the read must also reach an active turn.
            while True:
                try:
                    await asyncio.wait_for(inbox.changed.wait(), 2)
                except TimeoutError:
                    pass
                state = await check(ws, thread, cwd)
                if state == "idle" or (inbox.data and inbox.deliveries != before):
                    break
                inbox.changed.clear()
            if inbox.deliveries == before:
                raise RuntimeError("Codex did not read its Rooms input. Check the thread and restart attendance.")
            if not inbox.data:
                break
        # No unread follow-up. Report any begun turn left unanswered.
        fail = await asyncio.create_subprocess_exec(*command, "fail", "--dir", str(path.parent))
        if await fail.wait():
            raise RuntimeError("Could not report unfinished Rooms work.")


async def watch_connection(ws):
    await ws.wait_closed()
    raise RuntimeError("Lost the Codex connection. Restart attendance in the original thread.")


@contextmanager
def own_socket(path):
    # asyncio unlinks existing socket paths, including a live listener.
    with path.with_suffix(".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if path.is_socket():
            path.unlink()
        try:
            yield
        finally:
            if path.is_socket():
                path.unlink()


async def listen(path, command):
    from websockets.asyncio.client import unix_connect

    thread = os.environ["CODEX_THREAD_ID"]
    cwd = Path.cwd()
    home = Path(os.environ.get("CODEX_HOME", Path.home() / ".codex"))
    control = home / "app-server-control/app-server-control.sock"
    async with unix_connect(str(control), uri="ws://localhost/", open_timeout=5, close_timeout=1) as ws:
        await rpc(ws, "initialize", {"clientInfo": {"name": "rooms_peer", "version": "1"}})
        await ws.send('{"method":"initialized","params":{}}')
        await check(ws, thread, cwd)
        inbox = Inbox()
        async with await asyncio.start_unix_server(inbox.deliver, path):
            process = await asyncio.create_subprocess_exec(
                *command, "attend", "--dir", str(path.parent), stdout=asyncio.subprocess.PIPE, limit=MAX_PENDING
            )
            try:
                async with asyncio.TaskGroup() as group:
                    group.create_task(watch_connection(ws))
                    group.create_task(relay(process, inbox))
                    group.create_task(wake(ws, thread, cwd, inbox, command, path))
            finally:
                if process.returncode is None:
                    process.terminate()
                    await process.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["listen", "pending"])
    parser.add_argument("directory", type=Path)
    parser.add_argument("--glowcap", default="glowcap")
    args = parser.parse_args()
    os.umask(0o077)
    if args.action == "listen" and not os.environ.get("CODEX_THREAD_ID"):
        parser.error("Start from the Codex thread that will answer. CODEX_THREAD_ID is missing.")
    directory = args.directory.resolve()
    if args.action == "listen":
        directory.mkdir(mode=0o700, exist_ok=True)
    if directory.stat().st_uid != os.getuid() or directory.stat().st_mode & 0o077:
        parser.error("Use a private bot directory owned by this account.")
    path = directory / "codex.sock"
    command = [args.glowcap, "apps", "rooms", "bot"]
    if args.action == "pending":
        asyncio.run(pending(path))
    else:
        with own_socket(path):
            asyncio.run(listen(path, command))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, OSError, ExceptionGroup) as error:
        while isinstance(error, ExceptionGroup):
            error = error.exceptions[0]
        raise SystemExit(f"rooms-peer: {error}") from None
