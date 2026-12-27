"""Fixture integrity for `zig build interface-fixtures-check` (repository cwd).

Uses the pinned upstream Syrup implementation, not a compiler under test.
No arguments, writes, network, or extra dependencies. Exits nonzero on failure.
This checks authored fixture facts; it is not the future description validator.
"""

import importlib.util
import io
import unittest
from pathlib import Path
from typing import ClassVar

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("syrup", ROOT / "conformance/ocapn-conformance/upstream/contrib/syrup.py")
if SPEC is None or SPEC.loader is None:
    raise ImportError("the pinned Syrup reader is unavailable")
syrup = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(syrup)


class FixtureStream(io.BytesIO):
    # Upstream's whitespace loop treats empty bytes as whitespace at EOF.
    # Stop truncated repository fixtures instead of spinning until the deadline.
    def read(self, size=-1):
        data = super().read(size)
        if size > 0 and len(data) != size:
            raise EOFError("truncated Syrup fixture")
        return data


def read_canonical(data):
    stream = FixtureStream(data)
    value = syrup.syrup_read(stream)
    if stream.read() or syrup.syrup_encode(value) != data:
        raise ValueError("fixture is not one canonical Syrup value")
    return value


def record(value, label):
    if not isinstance(value, syrup.Record) or value.label.name != label:
        raise ValueError(f"expected {label} record")
    return value.args


class Fixtures(unittest.TestCase):
    contract_bytes: ClassVar[bytes]
    profiles: ClassVar[dict[str, object]]
    defs: ClassVar[dict[str, object]]
    messages: ClassVar[dict[str, object]]

    @classmethod
    def setUpClass(cls):
        cls.contract_bytes = (ROOT / "test/interface/contracts.syrup").read_bytes()
        version, cls.profiles, cls.defs = record(read_canonical(cls.contract_bytes), "glowcap:interface")
        if version != 1:
            raise ValueError("unexpected description version")
        cls.messages = read_canonical((ROOT / "test/interface/messages.syrup").read_bytes())

    def test_compound_reply_facts(self):
        version, profiles, definitions = record(
            read_canonical((ROOT / "test/interface/compounds.syrup").read_bytes()), "glowcap:interface"
        )
        self.assertEqual(version, 1)
        self.assertEqual(profiles, {"glowcap.values": 1})
        methods = record(definitions["compound.Source"], "interface")[0]
        self.assertEqual(set(methods), {"list", "limited", "tuple", "zero", "nested"})
        self.assertEqual(record(record(methods["list"], "method")[1], "list")[0].name, "symbol")
        base, limits = record(record(methods["limited"], "method")[1], "bounded")
        self.assertEqual(record(base, "list")[0].name, "symbol")
        self.assertEqual(limits, {"max_items": 2})
        self.assertEqual(record(record(methods["zero"], "method")[1], "tuple"), [[]])

    def test_scalar_bound_facts(self):
        version, profiles, definitions = record(
            read_canonical((ROOT / "test/interface/scalar_bounds.syrup").read_bytes()), "glowcap:interface"
        )
        self.assertEqual((version, profiles), (1, {"glowcap.values": 1}))
        for category in ("Integer", "Text"):
            empty = record(record(definitions[f"bounds.{category}Empty"], "type")[0], "bounded")
            self.assertEqual(empty[1], {})
            methods = record(definitions[f"bounds.{category}"], "interface")[0]
            self.assertEqual(len(methods), 28)
        integer, limits = record(record(definitions["bounds.IntegerSigned"], "type")[0], "bounded")
        self.assertEqual((integer.name, limits), ("integer", {"min": -(2**63), "max": 2**63 - 1}))
        text, limits = record(record(definitions["bounds.TextAlias"], "type")[0], "bounded")
        self.assertEqual(record(text, "ref"), ["bounds.TextBounded"])
        self.assertEqual(limits, {"min_bytes": 0, "max_bytes": 100})

    def methods(self, name):
        return record(self.defs[name], "interface")[0]

    def test_tasks_surface_and_public_creation_results(self):
        for name, names in {
            "tasks.Board": {"lists", "list", "add-list"},
            "tasks.TaskList": {"name", "count", "task", "add", "move"},
            "tasks.Task": {"text"},
        }.items():
            self.assertEqual(set(self.methods(name)), names)
        for owner, method, result in [
            ("tasks.Board", "add-list", "tasks.TaskList"),
            ("tasks.TaskList", "add", "tasks.Task"),
        ]:
            _, reply, convention = record(self.methods(owner)[method], "method")
            self.assertEqual(record(reply, "ref"), [result])
            self.assertEqual(convention.name, "loam.receipt")
        expected = {"tasks.Name": (1, 64), "tasks.Text": (1, 4096)}
        for name, (minimum, maximum) in expected.items():
            kind, bounds = record(record(self.defs[name], "type")[0], "bounded")
            self.assertEqual(kind.name, "string")
            self.assertEqual(bounds, {"min_bytes": minimum, "max_bytes": maximum})

    def test_integer_ranges_and_hostile_names(self):
        for name, lower, upper in [
            ("tasks.ListCount", 0, 16),
            ("tasks.TaskCount", 0, 256),
            ("tasks.Index", 0, 9223372036854775807),
            ("loam.Sequence", 1, 9223372036854775807),
        ]:
            kind, bounds = record(record(self.defs[name], "type")[0], "bounded")
            self.assertEqual(kind.name, "integer")
            self.assertEqual(bounds, {"min": lower, "max": upper})
        names = self.methods("fixture.Hostile")
        self.assertTrue({"then", "a-b", "a_b", "", "../escape"} <= names.keys())
        self.assertIn(False, self.methods("fixture.Direct"))
        self.assertNotIn(False, names)

    def test_prepared_pending_value_contract(self):
        parameters, reply, convention = record(self.methods("fixture.Prepared")["accept"], "method")
        self.assertEqual(reply.name, "undefined")
        self.assertEqual(convention.name, "loam.receipt")
        name, kind, optional = record(parameters[0], "parameter")
        self.assertEqual(name, "value")
        self.assertFalse(optional)
        self.assertEqual(record(kind, "promise")[0].name, "value")
        prepared = self.messages["prepared"]
        assert isinstance(prepared, list)
        verb, sequence, operation, argument = prepared
        self.assertEqual((verb.name, sequence, operation), ("mutate", 1, "accept"))
        self.assertEqual(record(argument, "fixture:ref"), ["pending"])

    def test_goblins_handoff_contract_and_independent_messages(self):
        params, result, convention = record(self.methods("fixture.Introducer")["get-greeter"], "method")
        self.assertEqual(params, [])
        self.assertEqual(record(result, "ref"), ["fixture.Direct"])
        self.assertEqual(convention.name, "call")
        self.assertEqual(syrup.syrup_encode(self.messages["introduce"]), b"[11'get-greeter]")
        self.assertEqual(syrup.syrup_encode(self.messages["handoff-call"]), b'[13"glowcap-carol]')
        self.assertEqual(
            self.messages["handoff-result"], "Hello glowcap-carol, I'm Bob, handed off directly from the exporter!"
        )

    def test_presence_keeps_omission_void_and_null_distinct(self):
        methods = self.methods("fixture.Presence")
        for name, optional in (("required", False), ("optional", True)):
            parameters, result, convention = record(methods[name], "method")
            _, kind, actual_optional = record(parameters[0], "parameter")
            self.assertEqual(
                (kind.name, actual_optional, result.name, convention.name), ("undefined", optional, "undefined", "call")
            )
        parameters, _, _ = record(methods["null-input"], "method")
        self.assertEqual(record(parameters[0], "parameter")[1].name, "null")
        self.assertEqual(record(methods["null-result"], "method")[1].name, "null")
        cases = self.messages["presence"]
        assert isinstance(cases, dict)
        self.assertEqual(cases["absent"], [])
        self.assertEqual(record(cases["void"][0], "void"), [])
        self.assertEqual(cases["one"], ["first"])
        self.assertEqual(cases["two"], ["first", "second"])

    def test_reference_closure(self):
        found = set()

        def visit(value):
            if isinstance(value, syrup.Record):
                if value.label.name == "ref":
                    found.add(value.args[0])
                for item in value.args:
                    visit(item)
            elif isinstance(value, dict):
                for item in value.values():
                    visit(item)
            elif isinstance(value, list):
                for item in value:
                    visit(item)

        visit(self.defs)
        self.assertTrue(found)
        self.assertFalse(found - self.defs.keys())
        self.assertEqual(self.profiles, {"glowcap.values": 1, "loam.receipt": 1})

    def test_receipt_envelope_is_not_an_ordinary_method_call(self):
        # Authored separately from the descriptions: exact symbol/string distinction.
        self.assertEqual(syrup.syrup_encode(self.messages["create"]), b'[6\'mutate1+3"add11"write tests]')
        self.assertEqual(syrup.syrup_encode(self.messages["sequence"]), b"[17'mutation-sequence]")
        self.assertEqual(syrup.syrup_encode(self.messages["direct"]), b'[5"hello]')

    def test_direct_receiver_has_two_required_values_and_undefined_reply(self):
        params, reply, convention = record(self.methods("fixture.DirectPair")[False], "method")
        self.assertEqual(
            [record(param, "parameter") for param in params],
            [["left", syrup.Symbol("value"), False], ["right", syrup.Symbol("value"), False]],
        )
        self.assertEqual(reply.name, "undefined")
        self.assertEqual(convention.name, "call")

    def test_direct_and_empty_named_invocation_are_distinct(self):
        self.assertEqual(syrup.syrup_encode(self.messages["direct-empty"]), b"[]")
        self.assertEqual(syrup.syrup_encode(self.messages["named-empty"]), b"[0']")

    def test_observation_has_five_positional_fields(self):
        tag, fields = record(record(self.defs["loam.Observation"], "type")[0], "record")
        self.assertEqual(tag, "access:observation")
        self.assertEqual(len(fields), 5)
        self.assertEqual(record(fields[0], "ref"), ["loam.Cursor"])
        self.assertEqual([f.name for f in fields[1:4]], ["value", "bool", "bool"])
        for name in ("poll", "receive"):
            params, _, _ = record(self.methods("loam.Receiver")[name], "method")
            self.assertEqual(len(params), 1)
            self.assertTrue(record(params[0], "parameter")[2])

    def test_trailing_and_noncanonical_input_fail(self):
        for data in (self.contract_bytes + b"f", b"01+", self.contract_bytes[:-1]):
            with self.assertRaises((ValueError, syrup.SyrupDecodeError, EOFError, IndexError)):
                read_canonical(data)


if __name__ == "__main__":
    unittest.main()
