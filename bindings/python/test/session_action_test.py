"""A parked action belongs to the session that produced it, even after release."""

from __future__ import annotations

import asyncio
import ctypes
import unittest
from unittest.mock import patch

from glowcap import _action
from glowcap import _constants as _abi
from glowcap._ffi_host import _HostAction, _HostPumpHooks
from glowcap._host_action_gen import HOST_ACTION_CLOSE, HOST_ACTION_FLUSH


class _Session:
    def __init__(self) -> None:
        self.calls: list[str] = []
        self.released = False

    def request_flush(self) -> int:
        self.calls.append("request_flush")
        return 1

    def close_after_flush(self, result: int) -> None:
        self.calls.append(f"close_after_flush {result}")


class _Host:
    def __init__(self, sessions: dict[int, _Session]) -> None:
        self.sessions = sessions
        self.raw = ctypes.c_void_p(1)
        self.action_handlers = _action._Handlers(self)

    def get_session(self, ptr: int) -> _Session | None:
        return self.sessions.get(ptr)


class SessionActionTest(unittest.TestCase):
    def test_parked_actions_wake_only_the_original_session(self) -> None:
        ptr = 7
        original, replacement = _Session(), _Session()
        host = _Host({ptr: original})

        def drain(raw, hooks_ptr, _acted, _yielded) -> int:
            hooks = ctypes.cast(hooks_ptr, ctypes.POINTER(_HostPumpHooks)).contents
            for kind, arm in ((HOST_ACTION_FLUSH, hooks.flush), (HOST_ACTION_CLOSE, hooks.close)):
                action = _HostAction(kind=kind, session=ptr, result=3)
                self.assertEqual(arm(hooks.ctx, raw, ctypes.byref(action), None), _abi.OK)
            return _abi.OK

        async def run() -> None:
            with patch.object(_action._host, "glowcap_host_pump_drain", drain):
                stale, _, failure = _action._park_actions(host)
                self.assertIsNone(failure)
                original.released = True
                host.sessions[ptr] = replacement
                for action in stale:
                    await _action._run_action(host, action)
                self.assertEqual(original.calls, [])
                self.assertEqual(replacement.calls, [])

                fresh, _, failure = _action._park_actions(host)
                self.assertIsNone(failure)
                for action in fresh:
                    await _action._run_action(host, action)
                self.assertEqual(replacement.calls, ["request_flush", "close_after_flush 3"])

        asyncio.run(run())


if __name__ == "__main__":
    unittest.main()
