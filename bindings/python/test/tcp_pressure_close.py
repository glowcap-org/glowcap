"""Real TCP witnesses for pressure-close reader handoff and bounded abort."""

from __future__ import annotations

import asyncio

from glowcap import GlowcapError, Host, tcp
from glowcap import _constants as _abi
from held_channel import accept, dial, retire


async def exercise_pressure_close(case: str) -> None:
    loop = asyncio.get_running_loop()
    accepted = loop.create_future()

    def connected(reader, writer) -> None:
        accepted.set_result((reader, writer))

    server = await asyncio.start_server(connected, "127.0.0.1", 0)
    channel = await tcp._open_byte_channel("127.0.0.1", server.sockets[0].getsockname()[1])
    remote_read, remote_write = await accepted
    pending: list[asyncio.Task] = []
    try:
        if case == "ordinary":
            channel.close()
            # The partner has not ended its writes: an ordinary close must
            # finish without the EOF a pressure close waits for.
            await asyncio.wait_for(channel.wait_closed(), 1)
            assert not remote_write.is_closing()
            return
        if case == "unread":
            remote_write.write(bytes(8192))
            await remote_write.drain()
        else:
            reading = asyncio.create_task(channel.read())
            pending.append(reading)
            await asyncio.sleep(0)
            assert channel._reading
        terminal = b"terminal pressure reason"
        await channel.write(terminal)
        channel._close_after_abort()
        closing = asyncio.create_task(channel.wait_closed())
        pending.append(closing)
        assert await asyncio.wait_for(remote_read.read(), 1) == terminal
        assert not closing.done(), "the peer still owns its write direction"
        if case == "abort":
            # Session's existing deadline uses precisely this abort. It must
            # release both the pending read and the coordinator's handoff.
            channel.abort()
        else:
            remote_write.write(b"discard this after the terminal EOF")
            await remote_write.drain()
            remote_write.write_eof()
        await asyncio.wait_for(closing, 1)
        if case == "armed":
            assert await asyncio.wait_for(reading, 1) is None, "terminal input reached the protocol reader"
    finally:
        channel.abort()
        remote_write.transport.abort()
        for task in pending:
            if not task.done():
                task.cancel()
        await asyncio.gather(*pending, return_exceptions=True)
        server.close()
        await server.wait_closed()


async def exercise_session_pressure_close(pressure: bool) -> None:
    """The real core selects the drain only for a flushed pressure abort."""
    connected = asyncio.get_running_loop().create_future()

    def incoming(reader, writer) -> None:
        connected.set_result(tcp._TcpByteChannel(reader, writer))

    listener = await asyncio.start_server(incoming, "127.0.0.1", 0)
    client_end = await tcp._open_byte_channel("127.0.0.1", listener.sockets[0].getsockname()[1])
    server_end = await connected
    server_end.designator_scheme = _abi.DESIGNATOR_SCHEME_ADDRESS
    server, client = Host(), Host()
    pending: list[asyncio.Future] = []
    try:
        server.publish("echo", lambda _verb, args: args[0])
        accepted, dialed = await asyncio.gather(accept(server, server_end), dial(client, client_end))
        served = accepted.serve()
        pending.extend((served, dialed.serve()))
        if pressure:
            server.set_memory_limit(server.least_memory_limit())
            server.set_memory_patience(20)
            asking = asyncio.ensure_future(dialed.fetch("echo"))
            pending.append(asking)
            outcome = (await asyncio.wait_for(asyncio.gather(served, return_exceptions=True), 3))[0]
            assert isinstance(outcome, GlowcapError) and outcome.abort is not None, repr(outcome)
            assert "OutOfMemory" in outcome.abort.error_name
            retired = (await asyncio.wait_for(asyncio.gather(accepted.closed(), return_exceptions=True), 3))[0]
            assert retired is outcome, "the reader and terminal observer disagree on the pressure failure"
            await asyncio.wait_for(asyncio.gather(asking, return_exceptions=True), 3)
        else:
            await asyncio.wait_for(accepted.close(), 3)
        assert server_end._discarding == pressure, "the core's 0/1 disposition selected the wrong TCP close"
    finally:
        await retire((server, client), (server_end, client_end), pending)
        listener.close()
        await listener.wait_closed()
