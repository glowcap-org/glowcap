"""Iroh transport failure observability: readiness faults, failed cancels, and
interrupted closes settle every waiter and dial exactly once and release the
netlayer."""

from __future__ import annotations

import asyncio

from glowcap import GlowcapError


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
