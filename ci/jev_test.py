"""Contract tests for Jev request, response, and cache handling with a stub transport."""

import copy
import http.client
import json
import tempfile
import unittest
from contextlib import nullcontext
from pathlib import Path
from typing import Any
from unittest import mock

import jev

DESCRIPTIONS = {"browser": "Checks the browser UI.", "core": "Checks the native protocol core."}
DOMAINS = ["browser"]


def response(values=None):
    answers = {}
    for phase, value in (values or {"browser": 2.5, "core": 0}).items():
        low = int(value)
        probabilities = {str(index): 0.0 for index in range(4)}
        probabilities[str(low)] = 1 - (value - low)
        if low < 3:
            probabilities[str(low + 1)] = value - low
        answers[phase] = {
            "type": "score",
            "score": value,
            "confidence": 0.5,
            "legend": {str(index): level for index, level in enumerate(jev.LEVELS)},
            "probabilities": probabilities,
        }
    return {"model": jev.MODEL, "answers": answers, "usage": {"input_tokens": 100, "output_tokens": 12}}


class AdapterTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.cache = Path(self.temporary.name) / "caller-cache"
        self.network = mock.patch.object(jev.http.client, "HTTPSConnection")
        self.connection_factory = self.network.start()
        self.addCleanup(self.network.stop)

    def call(self, token="test-only", domains=DOMAINS, descriptions=DESCRIPTIONS):
        return jev.scores(self.cache, token, domains, descriptions)

    def http(self, body=None, status=200):
        connection = self.connection_factory.return_value
        wire = connection.getresponse.return_value
        wire.status = status
        wire.read1.side_effect = [jev._canonical(body or response()), b""]
        return connection

    def test_one_fixed_request_contains_only_the_coarse_allowlisted_inputs(self):
        connection = self.http()
        self.assertEqual(self.call(), {"browser": 3, "core": 0})
        self.connection_factory.assert_called_once_with("api.typesafe.ai", timeout=10)
        args, kwargs = connection.request.call_args
        self.assertEqual(args, ("POST", "/v1/systemone"))
        payload = json.loads(kwargs["body"])
        self.assertEqual(set(payload), {"model", "state", "questions"})
        self.assertEqual(payload["model"], "jev-1.14.0")
        self.assertEqual(payload["state"], {"changed_domains": DOMAINS})
        self.assertEqual(set(payload["questions"]), set(DESCRIPTIONS))
        for phase, question in payload["questions"].items():
            self.assertEqual(question["type"], "score")
            self.assertEqual(question["criteria"], list(jev.LEVELS))
            self.assertIn(DESCRIPTIONS[phase], question["instructions"])
            self.assertIn(jev.PROMPT_VERSION, question["instructions"])
        self.assertNotIn(b"test-only", kwargs["body"])
        self.assertEqual(kwargs["headers"]["Authorization"], "Bearer test-only")
        connection.request.assert_called_once()
        connection.close.assert_called_once()

    def test_atomic_cache_replays_without_a_token_or_environment_access(self):
        self.http()
        self.assertEqual(self.call(), {"browser": 3, "core": 0})
        files = list(self.cache.iterdir())
        self.assertEqual(len(files), 1)
        self.assertRegex(files[0].name, r"^[a-f0-9]{64}\.json$")
        self.assertNotIn("test-only", files[0].read_text())
        self.connection_factory.reset_mock()
        with mock.patch.dict("os.environ", {"TYPESAFE_API_KEY": "do-not-read"}):
            self.assertEqual(self.call(token=None), {"browser": 3, "core": 0})
        self.connection_factory.assert_not_called()

    def test_entire_canonical_request_including_prompt_model_and_descriptions_keys_cache(self):
        self.http()
        self.call()
        cases: list[tuple[dict[str, Any], tuple[str, str] | None]] = [
            ({"domains": ["core"]}, None),
            ({"descriptions": {**DESCRIPTIONS, "core": "Checks core libraries."}}, None),
            ({}, ("PROMPT_VERSION", "different-prompt")),
            ({}, ("MODEL", "different-model")),
        ]
        for arguments, constants in cases:
            with (
                self.subTest(arguments=arguments, constants=constants),
                mock.patch.object(jev, *constants) if constants else nullcontext(),
            ):
                self.assertEqual(self.call(token=None, **arguments), {})
        self.assertEqual(
            self.call(
                token=None, domains=["browser", "browser"], descriptions=dict(reversed(list(DESCRIPTIONS.items())))
            ),
            {"browser": 3, "core": 0},
        )

    def test_missing_credentials_and_invalid_inputs_make_no_request(self):
        self.assertEqual(self.call(token=None), {})
        cases: list[dict[str, Any]] = [
            {"domains": []},
            {"domains": ["src/core.zig"]},
            {"descriptions": {}},
            {"descriptions": {"core": "raw/path"}},
            {"token": "unsafe\nheader"},
        ]
        for arguments in cases:
            with self.subTest(arguments=arguments):
                self.assertEqual(self.call(**arguments), {})
        self.connection_factory.assert_not_called()

    def test_the_whole_response_is_required_before_any_hint_or_cache_is_returned(self):
        malformed = []
        for key in ("model", "usage", "answers"):
            item = response()
            item.pop(key)
            malformed.append(item)
        item = response()
        item["model"] = "jev-latest"
        malformed.append(item)
        for value in (True, "2", -1, 4, float("nan"), float("inf")):
            item = response()
            item["answers"]["core"]["score"] = value
            malformed.append(item)
        for field, field_value in (
            ("type", "choice"),
            ("confidence", True),
            ("legend", {}),
            ("probabilities", {"0": 1}),
            ("score", 2),
        ):
            item = response()
            item["answers"]["core"][field] = field_value
            malformed.append(item)
        item = response()
        item["answers"].pop("core")
        malformed.append(item)
        item = response()
        item["answers"]["extra"] = copy.deepcopy(item["answers"]["core"])
        malformed.append(item)
        for item in malformed:
            with self.subTest(item=item), mock.patch.object(jev, "_request", return_value=json.dumps(item).encode()):
                self.assertEqual(self.call(), {})
                self.assertFalse(self.cache.exists())

    def test_failures_never_retry_and_redirects_are_not_followed(self):
        for status in (301, 302, 307, 308, 401, 429, 503):
            with self.subTest(status=status):
                connection = self.http(status=status)
                connection.request.reset_mock()
                self.assertEqual(self.call(), {})
                connection.request.assert_called_once()
        for failure in (TimeoutError(), OSError(), http.client.HTTPException()):
            with self.subTest(failure=failure):
                connection = self.connection_factory.return_value
                connection.request.reset_mock()
                connection.request.side_effect = failure
                self.assertEqual(self.call(), {})
                connection.request.assert_called_once()

    def test_corrupt_oversized_or_duplicate_key_cached_answers_stay_offline(self):
        self.http()
        self.call()
        target = next(self.cache.iterdir())
        self.connection_factory.reset_mock()
        for raw in (b"not JSON", b"x" * (jev.MAX_RESPONSE_BYTES + 1), b'{"model":"old","model":"new"}'):
            with self.subTest(raw_length=len(raw)):
                target.write_bytes(raw)
                self.assertEqual(self.call(), {})
        self.connection_factory.assert_not_called()

    def test_response_read_has_a_size_limit_and_deadline(self):
        connection = self.http()
        connection.getresponse.return_value.read1.side_effect = [b"x" * (jev.MAX_RESPONSE_BYTES + 1)]
        self.assertEqual(self.call(), {})
        self.http()
        with mock.patch.object(jev.time, "monotonic", side_effect=[0, 1, 11]):
            self.assertEqual(self.call(), {})
        self.assertFalse(self.cache.exists())

    def test_deeply_nested_response_uses_the_deterministic_fallback(self):
        malformed = b"[" * 10000 + b"]" * 10000
        with mock.patch.object(jev, "_request", return_value=malformed):
            self.assertEqual(self.call(), {})
        self.assertFalse(self.cache.exists())

    def test_all_four_levels_and_ties_quantize_to_strict_integers(self):
        for value, expected in ((0, 0), (0.49, 0), (0.5, 1), (1, 1), (1.5, 2), (2, 2), (2.5, 3), (3, 3)):
            with (
                self.subTest(value=value),
                mock.patch.object(jev, "_request", return_value=jev._canonical(response({"core": value}))),
            ):
                result = self.call(descriptions={"core": f"Checks core behavior at level {value}."})
                self.assertEqual(result, {"core": expected})
                self.assertIs(type(result["core"]), int)

    def test_failed_atomic_cache_publish_leaves_no_temporary_or_partial_answer(self):
        self.http()
        with mock.patch.object(jev.os, "link", side_effect=OSError("cache unavailable")):
            self.assertEqual(self.call(), {})
        self.assertEqual(list(self.cache.iterdir()), [])

    def test_concurrent_cache_publish_keeps_the_first_answer(self):
        self.http()
        link = jev.os.link

        def publish_first(temporary, target):
            target.write_bytes(jev._canonical(response({"browser": 0, "core": 2})))
            link(temporary, target)

        with mock.patch.object(jev.os, "link", side_effect=publish_first):
            self.assertEqual(self.call(), {"browser": 0, "core": 2})
        self.assertEqual(self.call(token=None), {"browser": 0, "core": 2})
        self.assertEqual(len(list(self.cache.iterdir())), 1)


if __name__ == "__main__":
    unittest.main()
