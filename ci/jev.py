"""Optional CI relevance hints for a local replay.

The caller owns the cache directory, explicitly supplies a token, and freezes
the coarse domain labels and short public phase descriptions before calling.
No environment, Git state, paths, logs, or free-form change text is collected.
HTTP and Score contracts: https://docs.typesafe.ai/api/system-one
"""

from __future__ import annotations

import hashlib
import http.client
import json
import math
import os
import re
import tempfile
import time
from collections.abc import Mapping, Sequence
from pathlib import Path
from typing import Literal, TypedDict

MODEL = "jev-1.14.0"
PROMPT_VERSION = "ci-phase-relevance-v1"
TIMEOUT_SECONDS = 10
MAX_RESPONSE_BYTES = 256 * 1024
LEVELS = (
    "The phase checks behavior outside every changed domain.",
    "The phase checks a neighboring concern that could share a dependency.",
    "The phase checks behavior that consumes a changed domain.",
    "The phase directly checks behavior owned by a changed domain.",
)
LABEL = re.compile(r"[a-z][a-z0-9-]{0,63}\Z")


class Score(TypedDict):
    type: Literal["score"]
    instructions: str
    criteria: list[str]


class Payload(TypedDict):
    model: str
    state: dict[str, list[str]]
    questions: dict[str, Score]


def _canonical(value: object) -> bytes:
    return json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False).encode("utf-8")


def _payload(domains: Sequence[str], descriptions: Mapping[str, str]) -> Payload:
    if isinstance(domains, (str, bytes)) or not 1 <= len(domains) <= 64 or not 1 <= len(descriptions) <= 128:
        raise ValueError("bounded labels and descriptions required")
    if any(not isinstance(label, str) or not LABEL.fullmatch(label) for label in domains):
        raise ValueError("coarse domain label required")
    questions: dict[str, Score] = {}
    for phase, description in sorted(descriptions.items()):
        if not isinstance(phase, str) or not LABEL.fullmatch(phase):
            raise ValueError("phase label required")
        if (
            not isinstance(description, str)
            or not 1 <= len(description) <= 240
            or not description.isascii()
            or not description.isprintable()
            or any(character in description for character in "/\\`")
        ):
            raise ValueError("short plain phase description required")
        questions[phase] = Score(
            type="score",
            instructions=(
                f"{PROMPT_VERSION}. Rate this phase's relevance to the coarse changed domains "
                f"in state.changed_domains: {description} "
                "Rate relevance only. The planner decides which checks run."
            ),
            criteria=list(LEVELS),
        )
    return {"model": MODEL, "state": {"changed_domains": sorted(set(domains))}, "questions": questions}


def _number(value: object, maximum: float) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool) and 0 <= value <= maximum


def _validate(response: object, phases: Mapping[str, object]) -> dict[str, int]:
    if not isinstance(response, dict) or set(response) != {"model", "answers", "usage"}:
        raise ValueError("response envelope")
    if response["model"] != MODEL:
        raise ValueError("model mismatch")
    usage = response["usage"]
    if (
        not isinstance(usage, dict)
        or set(usage) != {"input_tokens", "output_tokens"}
        or any(type(value) is not int or value < 0 for value in usage.values())
    ):
        raise ValueError("usage")
    answers = response["answers"]
    if not isinstance(answers, dict) or set(answers) != set(phases):
        raise ValueError("answer coverage")
    scores = {}
    legend = {str(index): level for index, level in enumerate(LEVELS)}
    for phase, answer in answers.items():
        if (
            not isinstance(answer, dict)
            or set(answer) != {"type", "score", "confidence", "legend", "probabilities"}
            or answer["type"] != "score"
            or answer["legend"] != legend
            or not _number(answer["score"], 3)
            or not _number(answer["confidence"], 1)
        ):
            raise ValueError("Score answer")
        probabilities = answer["probabilities"]
        if (
            not isinstance(probabilities, dict)
            or set(probabilities) != set(legend)
            or not all(_number(value, 1) for value in probabilities.values())
            or not math.isclose(sum(probabilities.values()), 1, abs_tol=0.001)
        ):
            raise ValueError("Score distribution")
        expected = sum(index * probabilities[str(index)] for index in range(4))
        if not math.isclose(answer["score"], expected, abs_tol=0.01):
            raise ValueError("inconsistent Score")
        # Quantize fractional API expectations to the nearest level and round ties up.
        scores[phase] = math.floor(answer["score"] + 0.5)
    return scores


def _json(raw: bytes) -> object:
    def pairs(items):
        result = {}
        for key, value in items:
            if key in result:
                raise ValueError("duplicate JSON key")
            result[key] = value
        return result

    return json.loads(raw, object_pairs_hook=pairs)


def _request(body: bytes, token: str) -> bytes:
    # http.client performs no redirects or automatic retries, and ignores proxy
    # environment variables. Only this fixed TLS host receives the token.
    connection = http.client.HTTPSConnection("api.typesafe.ai", timeout=TIMEOUT_SECONDS)
    deadline = time.monotonic() + TIMEOUT_SECONDS
    try:
        connection.request(
            "POST",
            "/v1/systemone",
            body=body,
            headers={
                "Authorization": f"Bearer {token}",
                "Content-Type": "application/json",
                "Accept": "application/json",
            },
        )
        transport = connection.sock
        if transport is None:
            raise ValueError("connection unavailable")
        transport.settimeout(max(0.001, deadline - time.monotonic()))
        response = connection.getresponse()
        if response.status != 200:
            raise ValueError("service unavailable")
        chunks: list[bytes] = []
        size = 0
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("response deadline")
            transport.settimeout(remaining)
            chunk = response.read1(min(16384, MAX_RESPONSE_BYTES + 1 - size))
            if not chunk:
                return b"".join(chunks)
            size += len(chunk)
            if size > MAX_RESPONSE_BYTES:
                raise ValueError("oversized response")
            chunks.append(chunk)
    finally:
        connection.close()


def _write(cache: Path, target: Path, body: bytes) -> None:
    cache.mkdir(parents=True, exist_ok=True)
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(dir=cache, prefix=".jev-", delete=False) as output:
            temporary = Path(output.name)
            output.write(body)
            output.flush()
            os.fsync(output.fileno())
        os.link(temporary, target)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def scores(cache: Path, token: str | None, domains: Sequence[str], descriptions: Mapping[str, str]) -> dict[str, int]:
    """Return complete 0..3 hints, or {} on unavailable or invalid input/state.

    A valid cache works offline. Cache misses make at most one request when
    the caller supplies a token. Failures return an empty mapping.
    Cache keys cover the entire canonical request, including rubric and model.
    """
    try:
        payload = _payload(domains, descriptions)
        body = _canonical(payload)
        target = cache / (hashlib.sha256(body).hexdigest() + ".json")
        try:
            with target.open("rb") as source:
                raw = source.read(MAX_RESPONSE_BYTES + 1)
        except FileNotFoundError:
            if (
                not isinstance(token, str)
                or not 1 <= len(token) <= 4096
                or any(ord(c) < 33 or ord(c) > 126 for c in token)
            ):
                return {}
            raw = _request(body, token)
            response = _json(raw)
            result = _validate(response, payload["questions"])
            try:
                _write(cache, target, _canonical(response))
            except FileExistsError:
                # A concurrent replay committed the answer for this key first.
                with target.open("rb") as source:
                    raw = source.read(MAX_RESPONSE_BYTES + 1)
            else:
                return result
        if len(raw) > MAX_RESPONSE_BYTES:
            return {}
        return _validate(_json(raw), payload["questions"])
    except (OSError, ValueError, TypeError, OverflowError, RecursionError, http.client.HTTPException):
        return {}
