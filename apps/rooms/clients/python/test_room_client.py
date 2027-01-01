import asyncio
import pathlib
import sys
import unittest
from contextlib import redirect_stdout
from io import StringIO
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock, patch

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[3] / "_demo"))
from python_path import add_bindings_path

add_bindings_path()

from _protocol_gen import ARRIVE, DEPART, MEMBERSHIP_ENDED, PUBLICATION_FIELDS, ROOM_SENDER, STAY  # noqa: E402
from glowcap import BreakCause, BreakOrigin, BreakReason, GlowcapError, Session, VowBroken  # noqa: E402
from room_client import MAX_UNREAD_LINES, Room, _read_presence, _room, _watch_room_event, flattened  # noqa: E402
from rooms_cli import enter_or_open, error_code  # noqa: E402
from rooms_codes import NO_SUCH_ROOM, ROOM_EXISTS  # noqa: E402


def _refused(reason: str) -> VowBroken:
    """A break as the room's refusal arrives: a partner wrote its reason."""
    return VowBroken(reason, BreakCause(BreakOrigin.PARTNER, BreakReason.APPLICATION))


class _Directory:
    """A directory that answers each verb from a script of outcomes."""

    def __init__(self, enter: list, opened: list):
        self.enter_outcomes = enter
        self.open_outcomes = opened

    @staticmethod
    async def _answer(outcomes: list):
        outcome = outcomes.pop(0)
        if isinstance(outcome, BaseException):
            raise outcome
        return outcome

    async def enter(self, _name: str):
        return await self._answer(self.enter_outcomes)

    async def open(self, _name: str):
        return await self._answer(self.open_outcomes)


class EnterOrOpenTests(unittest.TestCase):
    def test_the_code_is_read_from_the_broken_reason_not_the_display(self) -> None:
        self.assertEqual(error_code(_refused(f"{NO_SUCH_ROOM}: no room named lobby")), NO_SUCH_ROOM)
        self.assertEqual(error_code(_refused("no code here")), "")
        # A failure that is not the room's answer never reads as one, whatever it says.
        self.assertEqual(error_code(GlowcapError(-1, f"{NO_SUCH_ROOM}: x")), "")
        unreachable = BreakCause(BreakOrigin.LOCAL, BreakReason.PEER_UNREACHABLE)
        self.assertEqual(error_code(VowBroken(f"{NO_SUCH_ROOM}: x", unreachable)), "")

    def test_a_missing_room_is_opened_and_a_racing_open_enters(self) -> None:
        fresh = _Directory([_refused(f"{NO_SUCH_ROOM}: none")], ["opened"])
        self.assertEqual(asyncio.run(enter_or_open(fresh, "lobby")), "opened")
        raced = _Directory([_refused(f"{NO_SUCH_ROOM}: none"), "entered"], [_refused(f"{ROOM_EXISTS}: taken")])
        self.assertEqual(asyncio.run(enter_or_open(raced, "lobby")), "entered")

    def test_any_other_failure_is_raised_as_it_came(self) -> None:
        broken = _refused("not-registered: register first")
        with self.assertRaises(VowBroken):
            asyncio.run(enter_or_open(_Directory([broken], []), "lobby"))
        with self.assertRaises(GlowcapError):
            asyncio.run(enter_or_open(_Directory([GlowcapError(-1, "io")], []), "lobby"))


class TerminalClientContractTests(unittest.TestCase):
    def test_a_textless_offline_snapshot_keeps_the_original_member_names(self) -> None:
        import client

        directory = AsyncMock()
        directory.list.return_value = SimpleNamespace(rooms=[], next=None)
        room = Room(Mock(spec_set=Session))
        room._inbox("notify", [ROOM_SENDER, False, "offline", "Ari"])
        room._inbox("notify", [ROOM_SENDER, "", "offline", "李", "Bo", "Bea"])
        room._finish()
        output = StringIO()
        with (
            patch.object(client.Directory, "connect", AsyncMock(return_value=directory)),
            patch.object(client.Room, "subscribe", AsyncMock(return_value=room)),
            patch.object(room, "leave", AsyncMock()),
            redirect_stdout(output),
            self.assertRaisesRegex(RuntimeError, "missing: Ari, bo, 李"),
        ):
            asyncio.run(client.run_client("test", "lobby", "Ada", "hello", ["李", "Ari", "bo"]))
        self.assertIn('[Ada] Offline: "李"', output.getvalue())
        self.assertIn('[Ada] Offline: "Bo"', output.getvalue())
        self.assertIn('[Ada] Offline: "Bea"', output.getvalue())
        self.assertNotIn("Ari", output.getvalue())

    def test_offline_tail_uses_granted_member_names_and_a_bounded_list(self) -> None:
        def presence(names):
            args = [ROOM_SENDER, "Roster update", "offline", *names]
            return _read_presence(args[0], args[1], args)

        valid = ["Ada, Bo", "🦉" * 16]
        self.assertEqual(presence(valid).names, valid)
        self.assertIsNotNone(presence(["Ada"] * 256))
        self.assertIsNone(presence(["Ada"] * 257))
        for invalid in ("HERE", "🦉" * 17, "Ada\u202e"):
            self.assertIsNone(presence(["Ada", invalid]))

    def test_a_printed_line_carries_no_terminal_controls(self) -> None:
        self.assertEqual(flattened("Eve: \x1b[2J\nAda: hi\u202e"), "Eve:  [2J Ada: hi ")
        self.assertEqual(flattened("Ève 🦉\u200d李"), "Ève 🦉\u200d李")

    def test_unread_lines_stop_at_the_named_ceiling(self) -> None:
        room = Room(Mock(spec_set=Session))
        for at in range(MAX_UNREAD_LINES):
            room._emit("peer", str(at))
        with self.assertRaisesRegex(RuntimeError, str(MAX_UNREAD_LINES)):
            room._emit("peer", "one more")
        self.assertEqual(room._lines.qsize(), MAX_UNREAD_LINES)

    def test_membership_ended_is_the_last_line_and_ends_the_stream(self) -> None:
        room = Room(Mock(spec_set=Session))
        room._inbox("notify", [ROOM_SENDER, "kicked by the steward", MEMBERSHIP_ENDED])
        self.assertTrue(room._ended)
        last = room._lines.get_nowait()
        self.assertEqual((last.sender, last.text, last.system), (ROOM_SENDER, "kicked by the steward", True))
        self.assertRegex(str(room._failure), "kicked by the steward")
        with self.assertRaisesRegex(ValueError, "membership-ended notify takes one reason"):
            Room(Mock(spec_set=Session))._inbox("notify", [ROOM_SENDER, "", MEMBERSHIP_ENDED])
        with self.assertRaisesRegex(ValueError, "membership-ended notify takes one reason"):
            Room(Mock(spec_set=Session))._inbox("notify", ["ada", "bye", MEMBERSHIP_ENDED])
        with self.assertRaisesRegex(ValueError, "membership-ended notify takes one reason"):
            Room(Mock(spec_set=Session))._inbox("notify", [ROOM_SENDER, "bye", MEMBERSHIP_ENDED, "extra"])

    def test_malformed_watch_callbacks_are_refused(self) -> None:
        with self.assertRaisesRegex(ValueError, "malformed room watch"):
            _watch_room_event(["opened", "only-a-name"])
        self.assertEqual(
            _watch_room_event(["registered", "ada", 1, "00000000-0000-4000-8000-000000000001"]), ("registered", None)
        )
        with self.assertRaisesRegex(ValueError, "malformed registered watch"):
            _watch_room_event(["registered", "ada", 1, "not-a-registration-id"])
        with self.assertRaisesRegex(ValueError, "unknown watch event"):
            _watch_room_event(["renamed", "lobby"])

    def test_a_wire_null_is_an_unknown_count_and_an_absent_offer(self) -> None:
        foreign = _room(["lobby", None, "id-1", "foreign", "ocapn://x", "session", "participant"])
        assert foreign is not None
        self.assertIsNone(foreign.count)
        self.assertEqual(foreign.offers, "participant")
        closed = _room(["lobby", 2, "id-2", "local", "", "local", None])
        assert closed is not None
        self.assertEqual((closed.count, closed.offers), (2, None))
        self.assertIsNone(_room(["lobby", True, "id-3", "local", "", "local", None]))
        self.assertIsNone(_room(["lobby", 2, "id-4", "local", "", "local", "steward"]))
        self.assertEqual(len(PUBLICATION_FIELDS), 7)

    def test_presence_reads_every_generated_tail_with_its_effect(self) -> None:
        roster = _read_presence(ROOM_SENDER, "welcome", [ROOM_SENDER, "welcome", "roster", "ada", "bo"])
        assert roster is not None
        self.assertEqual((roster.kind, roster.names, roster.effect), ("roster", ["ada", "bo"], ARRIVE))
        gone = _read_presence(ROOM_SENDER, "bo left", [ROOM_SENDER, "bo left", "leave", "bo"])
        assert gone is not None
        self.assertEqual((gone.names, gone.effect), (["bo"], DEPART))
        typing = _read_presence(ROOM_SENDER, "", [ROOM_SENDER, "", "typing", "ada", True])
        assert typing is not None
        self.assertEqual((typing.names, typing.effect), (["ada"], STAY))
        self.assertIsNone(_read_presence("ada", "hi", ["ada", "hi"]))
        self.assertIsNone(_read_presence("ada", "hi", ["ada", "hi", "join", "bo"]))
        self.assertIsNone(_read_presence(ROOM_SENDER, "", [ROOM_SENDER, "", "typing", "ada"]))


if __name__ == "__main__":
    unittest.main()
