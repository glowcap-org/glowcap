"""A session's one writer task.

FLUSH and CLOSE actions wake it, and nothing that reads waits on a write, so a
partner slow to read cannot stop this side reading. Passes are counted: a
caller that must know its frames left waits for the first pass that began
after its request, which takes every frame the core had queued by then.
"""

from __future__ import annotations

import asyncio
from typing import TYPE_CHECKING, Protocol

from .. import _constants as _abi
from .._errors import GlowcapError

if TYPE_CHECKING:
    from .._host import Host


class WriterOwner(Protocol):
    """What the writer drives on its Session."""

    async def flush_outbound(self) -> None:
        """Take and write every queued frame. Each taken frame starts an action
        drain before its write. A raise has already retained its cause and
        retired the session."""
        ...

    def close_transport(self, *, after_flush: bool = False) -> None: ...

    def _finish_close(self, result: int) -> None:
        """Settle an explicit close with the CLOSE action's result."""
        ...

    def _own_writer(self, task: asyncio.Task[None]) -> None:
        """Register the running writer so Host release waits for it."""
        ...


class Outbound:
    __slots__ = (
        "_owner",
        "_phase",
        "_wake",
        "_take",
        "_stopped",
        "_started",
        "_finished",
        "_progress",
        "_close_result",
        "_task",
    )

    def __init__(self, owner: WriterOwner) -> None:
        self._owner = owner
        # idle, running, closing, or exited.
        self._phase = "idle"
        self._wake = asyncio.Event()
        self._take: asyncio.Future[None] | None = None
        self._stopped = False
        self._started = 0
        self._finished = 0
        self._progress = asyncio.Event()
        self._close_result: int | None = None
        self._task: asyncio.Task[None] | None = None

    @property
    def close_delivered(self) -> bool:
        """The core already ended this session. Reading is over, and the writer
        closes the transport after its final drain."""
        return self._close_result is not None

    @property
    def writing(self) -> bool:
        """Whether a pass is running or has been requested. While neither is
        true, no frame the core announced waits to be written."""
        return self._wake.is_set() or self._finished < self._started

    async def exited(self) -> None:
        """Return once no writer runs."""
        task = self._task
        if task is not None:
            await asyncio.wait((task,))

    def request(self) -> int:
        """Wake the writer to drain the core's outbound frames, starting it on
        first use. Returns before any byte is written, with the number of the
        pass that takes every frame queued so far, for :meth:`written`."""
        self._signal()
        covering = self._started + 1
        if self._phase == "idle":
            self._phase = "running"
            # A task starts on a later loop turn, so a CLOSE marks the phase
            # before the first pass reads it.
            task = asyncio.get_running_loop().create_task(self._run())
            self._task = task
            self._owner._own_writer(task)
        return covering

    async def written(self, covering: int) -> None:
        """Wait until pass ``covering`` has finished. A writer that exited
        first closed the transport, so frames it had not taken never leave."""
        while self._finished < covering:
            if self._phase == "exited":
                raise GlowcapError(_abi.ERR_CLOSED, "the connection closed before its queued frames were written")
            self._progress.clear()
            await self._progress.wait()

    def close_after_flush(self, result: int) -> None:
        """Close the transport once the writer has drained every frame the core
        queued ahead of this CLOSE, so a final abort or finish still reaches
        the partner."""
        self._close_result = result
        self.request()
        if self._phase == "running":
            self._phase = "closing"
        elif self._phase == "exited":
            self._owner.close_transport()
            self._owner._finish_close(result)

    def stop(self) -> None:
        """The transport closed under the writer: exit after any pass in
        flight."""
        self._stopped = True
        self._signal()

    def _signal(self) -> None:
        self._wake.set()
        if self._take is not None and not self._take.done():
            self._take.set_result(None)

    async def retry_take(self, host: Host) -> None:
        """A queued pass stays queued. Only a fresh request wakes this take."""
        self._take = asyncio.get_running_loop().create_future()
        try:
            await host.wait_for_take(self._take)
        finally:
            self._take = None

    def cancel(self) -> None:
        """End a pass whose write outlasted the session's close deadline."""
        if self._task is not None:
            self._task.cancel()

    async def _run(self) -> None:
        # Each wake drains everything queued, so FLUSH actions coalesce.
        try:
            while not self._stopped:
                if not self._wake.is_set():
                    await self._wake.wait()
                    continue
                self._wake.clear()
                # Read before the pass: a CLOSE that lands during it also wakes
                # the writer, so the next pass drains its frames and then closes.
                closing = self._phase == "closing"
                self._started += 1
                try:
                    await self._owner.flush_outbound()
                except Exception:
                    # flush_outbound retained the exact cause and retired the
                    # session.
                    break
                finally:
                    self._finished = self._started
                    self._progress.set()
                if closing:
                    self._owner.close_transport(after_flush=True)
                    break
        finally:
            self._phase = "exited"
            if self._close_result is not None:
                self._owner._finish_close(self._close_result)
            self._progress.set()
