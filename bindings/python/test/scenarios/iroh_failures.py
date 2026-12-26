"""Iroh transport failure observability: readiness faults, failed cancels, and
interrupted closes settle every waiter and dial exactly once and release the
netlayer."""

from __future__ import annotations

import asyncio

from glowcap import GlowcapError
from glowcap._constants import ERR_CLOSED as _ERR_CLOSED


async def _iroh_read_returns_one_chunk() -> None:
    from glowcap._constants import ERR_IO, WOULD_BLOCK
    from glowcap._constants_gen import IROH_EV_CLOSED, IROH_EV_READABLE
    from glowcap._iroh_async import _IrohLoop, _IrohTransport

    reads = iter((WOULD_BLOCK, 1, 2, _ERR_CLOSED))

    class Connection:
        def try_read_into(self, buf):
            value = next(reads, _ERR_CLOSED)
            if value == ERR_IO:
                raise GlowcapError(ERR_IO, "connection lost")
            if value < 0:
                return value
            buf[0] = value
            return 1

        def key(self):
            return 7

        def close(self):
            pass

    conn = Connection()
    loop = _IrohLoop(None)
    loop.register(conn)
    channel = _IrohTransport(conn, loop)
    asyncio.get_running_loop().call_soon(loop._dispatch, conn.key(), IROH_EV_READABLE | IROH_EV_CLOSED)
    first = await channel.read()
    assert await channel.read() == bytes([2])
    assert first == bytes([1])
    assert await channel.read() is None
    loop.unregister(conn)

    # A closed record only wakes the reader, and the library's answer decides.
    reads = iter((WOULD_BLOCK, ERR_IO))
    loop.register(conn)
    asyncio.get_running_loop().call_soon(loop._dispatch, conn.key(), IROH_EV_CLOSED)
    try:
        await channel.read()
    except GlowcapError as error:
        assert error.code == ERR_IO
    else:
        raise AssertionError("connection loss became a clean EOF")
    loop.unregister(conn)

    reads = iter((WOULD_BLOCK, 1))
    loop.register(conn)
    aio = asyncio.get_running_loop()
    aio.call_soon(loop._dispatch, conn.key(), IROH_EV_READABLE)
    aio.call_soon(channel.close)
    assert await channel.read() is None
    assert next(reads) == 1


async def _iroh_readiness_failure_settles_waiters_exactly() -> None:
    from glowcap.iroh import _IrohLoop

    failure = RuntimeError("iroh readiness drain failed")

    class Netlayer:
        def drain_ready(self, _buffer, _cap):
            raise failure

        def cancel_connect(self, _request_id):
            return None

    class Connection:
        def key(self):
            return 7

        def close(self):
            return None

    loop = _IrohLoop(Netlayer())
    connection = Connection()
    loop.register(connection)
    readable = loop.wait_readable(connection)
    writable = loop.wait_writable(connection)
    dial = asyncio.get_running_loop().create_future()
    loop._dials[11] = dial
    loop._on_ready()
    assert loop.failure is failure, "iroh loop replaced its readiness failure"
    for waiter in (readable, writable, dial):
        try:
            await waiter
        except BaseException as observed:
            assert observed is failure, "iroh waiter replaced its readiness failure"
        else:
            raise AssertionError("iroh readiness failure became a clean close")

    future = loop.wait_readable(connection)
    try:
        await future
    except BaseException as observed:
        assert observed is failure, "future iroh waiter lost the terminal failure"
    else:
        raise AssertionError("future iroh waiter observed a clean close")


async def _iroh_cancel_failure_never_skips_cleanup() -> None:
    from glowcap.iroh import _IrohLoop

    refusal = RuntimeError("iroh cancel_connect refused")

    class Netlayer:
        def __init__(self):
            self.cancelled = []

        def start_connect(self, _request_id, _node_id, _hints):
            return None

        def cancel_connect(self, request_id):
            self.cancelled.append(request_id)
            raise refusal

    class Connection:
        closed = False

        def key(self):
            return 7

        def close(self):
            self.closed = True

    # Closing: every dial is still cancelled and settled, every connection is
    # still released, and the first failed cancel becomes the loop's failure.
    netlayer = Netlayer()
    loop = _IrohLoop(netlayer)
    connection = Connection()
    loop.register(connection)
    first = asyncio.get_running_loop().create_future()
    second = asyncio.get_running_loop().create_future()
    loop._dials[11] = first
    loop._dials[12] = second
    loop.close()
    assert connection.closed, "a failed cancel skipped releasing a connection"
    assert netlayer.cancelled == [11, 12], netlayer.cancelled
    assert not loop._dials, "a failed cancel left a dial registered"
    for dial in (first, second):
        assert isinstance(dial.exception(), GlowcapError), "a failed cancel left a dial unsettled"
    assert loop.failure is refusal, "the failed cancel did not become the loop failure"

    # Cancelling a dial through its only caller: the failed cancel replaces the
    # cancellation, because the caller has no other way to see it, and the
    # netlayer is still closed.
    import os

    from glowcap import _iroh_async

    read_end, write_end = os.pipe()

    class DialNetlayer(Netlayer):
        closed = False

        last = None

        @classmethod
        async def open(cls, _config):
            cls.last = cls()
            return cls.last

        def readiness_fd(self):
            return read_end

        async def close(self):
            self.closed = True

    original = _iroh_async.IrohNetlayer
    _iroh_async.IrohNetlayer = DialNetlayer
    try:
        task = asyncio.ensure_future(_iroh_async._open_byte_channel("node", "", 0))
        await asyncio.sleep(0.01)
        task.cancel()
        try:
            await task
        except asyncio.CancelledError:
            raise AssertionError("a failed cancel was lost behind the dial's cancellation") from None
        except RuntimeError as observed:
            assert observed is refusal, "the dial raised something other than the cancel's failure"
    finally:
        _iroh_async.IrohNetlayer = original
        os.close(read_end)
        os.close(write_end)
    # The owner's close() cancels the still-registered dial once more; it cannot raise.
    assert set(DialNetlayer.last.cancelled) == {1}, DialNetlayer.last.cancelled
    assert DialNetlayer.last.closed, "a failed cancel left the netlayer open"


async def _iroh_interrupted_close_settles_every_dial() -> None:
    from glowcap.iroh import _IrohLoop

    class Netlayer:
        def __init__(self):
            self.cancelled = []

        def cancel_connect(self, request_id):
            self.cancelled.append(request_id)
            if len(self.cancelled) == 1:
                raise KeyboardInterrupt

    netlayer = Netlayer()
    loop = _IrohLoop(netlayer)
    first = asyncio.get_running_loop().create_future()
    second = asyncio.get_running_loop().create_future()
    loop._dials[11] = first
    loop._dials[12] = second
    try:
        loop.close()
    except KeyboardInterrupt:
        pass
    else:
        raise AssertionError("the interrupt did not reach the caller of close()")
    assert first.done() and second.done(), "an interrupted close left a dial unsettled"
    assert not loop._dials, "an interrupted close left a dial registered"
    first.exception()
    second.exception()


async def _iroh_interrupt_in_a_connection_close_settles_every_dial() -> None:
    from glowcap.iroh import _IrohLoop

    class Netlayer:
        def cancel_connect(self, _request_id):
            return None

    class Connection:
        def key(self):
            return 7

        def close(self):
            raise KeyboardInterrupt

    loop = _IrohLoop(Netlayer())
    loop.register(Connection())
    first = asyncio.get_running_loop().create_future()
    second = asyncio.get_running_loop().create_future()
    loop._dials[11] = first
    loop._dials[12] = second
    try:
        loop.close()
    except KeyboardInterrupt:
        pass
    else:
        raise AssertionError("the interrupt did not reach the caller of close()")
    assert first.done() and second.done(), "an interrupt in a connection close left a dial unsettled"
    assert not loop._dials, "an interrupt in a connection close left a dial registered"
    first.exception()
    second.exception()


async def _iroh_transport_close_releases_the_netlayer_after_a_failure() -> None:
    from glowcap._iroh_async import _IrohLoop, _IrohTransport

    first_failure = RuntimeError("connection close refused")
    second_failure = RuntimeError("loop close refused")

    class Netlayer:
        released = 0

        def _start_close_task(self):
            self.released += 1

    class Connection:
        def key(self):
            return 7

        def close(self):
            raise first_failure

    class Loop(_IrohLoop):
        closed_calls = 0

        def close(self, failure=None):
            self.closed_calls += 1
            raise second_failure

    netlayer = Netlayer()
    loop = Loop(object())
    transport = _IrohTransport(Connection(), loop, netlayer, owns_loop=True)
    try:
        transport.close()
    except RuntimeError as observed:
        assert observed is first_failure, "close raised something other than its first failure"
    else:
        raise AssertionError("a failed close was swallowed")
    assert loop.closed_calls == 1, "a failed connection close skipped closing the loop"
    assert netlayer.released == 1, "a failed close left the netlayer unreleased"


async def _iroh_failed_dial_rollback_joins_the_netlayer_release() -> None:
    from glowcap._iroh_async import _IrohLoop, _IrohTransport
    from glowcap._transport import _rollback_failed_transport

    close_failure = RuntimeError("connection close refused")

    class Netlayer:
        released = False
        joined = False
        task = None

        def _start_close_task(self):
            async def release():
                await asyncio.sleep(0.01)
                self.released = True

            if self.task is None:
                self.task = asyncio.get_running_loop().create_task(release())
            return self.task

        async def close(self):
            await self._start_close_task()
            self.joined = True

    class Connection:
        def key(self):
            return 7

        def close(self):
            raise close_failure

    class Loop(_IrohLoop):
        def close(self, failure=None):
            return None

    netlayer = Netlayer()
    transport = _IrohTransport(Connection(), Loop(object()), netlayer, owns_loop=True)
    primary = GlowcapError(_ERR_CLOSED, "establishment failed")
    await _rollback_failed_transport(primary, transport)
    assert netlayer.joined and netlayer.released, "rollback rejected before the netlayer release finished"
    assert primary.secondary == (close_failure,), primary.secondary


async def _iroh_transport_wait_closed_joins_after_a_failed_close() -> None:
    from glowcap._iroh_async import _IrohLoop, _IrohTransport

    close_failure = RuntimeError("connection close refused")
    join_failure = RuntimeError("netlayer release refused")

    class Netlayer:
        joined = False

        def _start_close_task(self):
            return None

        async def close(self):
            self.joined = True
            raise join_failure

    class Connection:
        def key(self):
            return 7

        def close(self):
            raise close_failure

    class Loop(_IrohLoop):
        def close(self, failure=None):
            return None

    netlayer = Netlayer()
    transport = _IrohTransport(Connection(), Loop(object()), netlayer, owns_loop=True)
    try:
        await transport.wait_closed()
    except RuntimeError as observed:
        assert observed is close_failure, "wait_closed raised something other than the first failure"
        assert observed.secondary == (join_failure,), observed.secondary
    else:
        raise AssertionError("wait_closed swallowed a failed close")
    assert netlayer.joined, "a failed close skipped the netlayer join"


async def _iroh_loop_close_runs_every_step_after_a_failure() -> None:
    from glowcap.iroh import _IrohLoop

    first_failure = RuntimeError("first connection close refused")
    second_failure = RuntimeError("second connection close refused")

    class Netlayer:
        def cancel_connect(self, _request_id):
            return None

    class Connection:
        def __init__(self, key, failure=None):
            self._key = key
            self.failure = failure
            self.closed = False

        def key(self):
            return self._key

        def close(self):
            self.closed = True
            if self.failure is not None:
                raise self.failure

    loop = _IrohLoop(Netlayer())
    first = Connection(1, first_failure)
    second = Connection(2, second_failure)
    loop.register(first)
    loop.register(second)
    woken = loop.wait_readable(second)
    dial = asyncio.get_running_loop().create_future()
    loop._dials[11] = dial
    try:
        loop.close()
    except RuntimeError as observed:
        assert observed is first_failure, "close raised something other than its first failure"
        assert observed.secondary == (second_failure,), observed.secondary
    else:
        raise AssertionError("a failed connection close was swallowed")
    assert second.closed, "a failed connection close skipped the next connection"
    assert woken.done() and woken.result() is False, "a failed connection close left a waiter parked"
    assert not loop._conns, "a failed connection close left connections registered"
    assert dial.done() and not loop._dials, "a failed connection close left a dial unsettled"
    assert loop.failure is first_failure, "the loop did not latch its first failure"
    try:
        await loop.wait_readable(first)
    except RuntimeError as observed:
        assert observed is first_failure
    else:
        raise AssertionError("a later wait on a failed-closed loop did not raise")
    dial.exception()


async def _iroh_transport_close_runs_every_step_in_order_after_an_interrupt() -> None:
    from glowcap._iroh_async import _IrohLoop, _IrohTransport

    order = []
    later_failure = RuntimeError("netlayer release refused")

    class Netlayer:
        def _start_close_task(self):
            order.append("release")
            raise later_failure

    class Connection:
        def key(self):
            return 7

        def close(self):
            order.append("connection")
            raise KeyboardInterrupt

    class Loop(_IrohLoop):
        def unregister(self, _conn):
            order.append("unregister")

        def close(self, failure=None):
            order.append("loop")

    transport = _IrohTransport(Connection(), Loop(object()), Netlayer(), owns_loop=True)
    try:
        transport.close()
    except KeyboardInterrupt as observed:
        assert observed.secondary == (later_failure,), observed.secondary
    else:
        raise AssertionError("the interrupt did not reach the caller of close()")
    assert order == ["unregister", "connection", "loop", "release"], order
