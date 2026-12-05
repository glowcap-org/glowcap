"""Replay the order of eligible browser jobs from a local JSON history.

Each run supplies `id`, ISO `start` (workflow creation) and `end` (last phase
completion), optional `domains`, and its full `phases` mapping. Each phase has
positive integer `seconds` and `result` (`pass`, `actionable`, or `unknown`).
An actionable failure requires independent confirmation from logs or a fix,
and `confirmed_at` records when that evidence became available.

The simulator starts all six phases at the same eligibility barrier. Runner
slots and phase duration drive simulated completion. The numbers estimate
ordering, without queue delays or changes to test selection.
"""

import argparse
import heapq
import json
import os
import sys
from collections import Counter
from collections.abc import Callable, Mapping
from dataclasses import dataclass
from datetime import datetime
from functools import cache
from pathlib import Path
from statistics import median

from groups import FOCUSED_PHASES, GROUPS
from inputs import DOMAINS, UNCLASSIFIED
from jev import scores

BROWSER = next(group for group in GROUPS if group.name == "browser")
PHASES = tuple(name for name in BROWSER.phases if name not in FOCUSED_PHASES)
RESULTS = {"pass", "actionable", "unknown"}
DOMAIN_NAMES = {domain.name for domain in DOMAINS} | {UNCLASSIFIED}
PHASE_DESCRIPTIONS = {
    "browser": "Tests Loam browser storage, the Rust Rooms browser client, the OCapN visualizer, and site rendering and tabs.",
    "browser-journeys": "Tests Rooms browser journeys, managed Rooms, sharing, the session graph, relay, and WebRTC.",
    **{
        name: "Runs one shard of concurrent Rooms browser product proofs."
        for name in PHASES
        if name.startswith("browser-proofs-")
    },
}
Hints = Callable[[tuple[str, ...], tuple[str, ...]], Mapping[str, int]]


@dataclass(frozen=True)
class Sample:
    seconds: int
    result: str
    confirmed_at: datetime | None = None


@dataclass(frozen=True)
class Run:
    id: int
    start: datetime
    end: datetime
    domains: tuple[str, ...]
    phases: Mapping[str, Sample]


def timestamp(value):
    parsed = datetime.fromisoformat(value)
    if parsed.tzinfo is None:
        raise ValueError("history timestamps must include a timezone")
    return parsed


def load(path):
    rows = json.loads(path.read_text())
    if not isinstance(rows, list) or not rows:
        raise ValueError("history must contain complete browser runs")
    ids = set()
    runs = []
    for row in rows:
        if not isinstance(row, dict) or not {"id", "start", "end", "phases"} <= row.keys():
            raise ValueError("each run requires id, start, end, and phases")
        ident, observations = row["id"], row["phases"]
        if type(ident) is not int or ident < 1 or ident in ids:
            raise ValueError("each run needs a unique positive integer id")
        start, end = timestamp(row["start"]), timestamp(row["end"])
        if start >= end or not isinstance(observations, dict) or observations.keys() != set(PHASES):
            raise ValueError(f"run {ident} needs a valid time window and all browser phases")
        domains = row.get("domains", [])
        if not isinstance(domains, list) or any(
            not isinstance(item, str) or item not in DOMAIN_NAMES for item in domains
        ):
            raise ValueError(f"run {ident} contains an unknown changed domain")
        phases = {}
        for name, sample in observations.items():
            if not isinstance(sample, dict) or not {"seconds", "result"} <= sample.keys():
                raise ValueError(f"run {ident} phase {name} needs seconds and result")
            elapsed, result = sample["seconds"], sample["result"]
            if type(elapsed) is not int or not 0 < elapsed <= (end - start).total_seconds():
                raise ValueError(f"run {ident} phase {name} has an invalid duration")
            if not isinstance(result, str) or result not in RESULTS:
                raise ValueError(f"run {ident} phase {name} has an invalid result")
            confirmed_at = None
            if result == "actionable":
                if "confirmed_at" not in sample:
                    raise ValueError(f"run {ident} phase {name} needs the failure confirmation time")
                confirmed_at = timestamp(sample["confirmed_at"])
                if confirmed_at < start:
                    raise ValueError(f"run {ident} phase {name} was confirmed before the run started")
            phases[name] = Sample(elapsed, result, confirmed_at)
        ids.add(ident)
        runs.append(Run(ident, start, end, tuple(sorted(set(domains))), phases))
    return sorted(runs, key=lambda run: (run.start, run.id))


class History:
    def __init__(self):
        self.samples: dict[str, list[int]] = {name: [] for name in PHASES}
        self.rated: Counter[str] = Counter()
        self.failed: Counter[str] = Counter()
        self.confirmations: list[tuple[datetime, str]] = []

    def add(self, run):
        for name, sample in run.phases.items():
            self.samples[name].append(sample.seconds)
            if sample.result == "pass":
                self.rated[name] += 1
            if sample.confirmed_at is not None:
                heapq.heappush(self.confirmations, (sample.confirmed_at, name))

    def confirm(self, cutoff):
        while self.confirmations and self.confirmations[0][0] <= cutoff:
            _, name = heapq.heappop(self.confirmations)
            self.rated[name] += 1
            self.failed[name] += 1

    def priority(self, name):
        # A beta(1, 9) prior gives unseen phases a 10% failure estimate. Use
        # buckets of one-tenth expected failures per runner-hour. Integer
        # arithmetic keeps the bucket stable across interpreters.
        durations = self.samples[name]
        typical = round(median(durations)) if durations else 15 * 60
        return 36000 * (self.failed[name] + 1) // ((self.rated[name] + 10) * typical)


def schedule(phases, order, slots):
    free = [0] * slots
    first_failure = None
    for name in order:
        sample = phases[name]
        finish = free[0] + sample.seconds
        heapq.heapreplace(free, finish)
        if sample.result == "actionable" and (first_failure is None or finish < first_failure):
            first_failure = finish
    return max(free), first_failure


def replay(runs, slots, hints: Hints | None = None):
    history = History()
    finished = iter(sorted(runs, key=lambda run: (run.end, run.id)))
    prior = next(finished, None)
    completion: dict[str, list[int]] = {name: [] for name in ("inventory", "historical", "jev")}
    first_failure: dict[str, list[int]] = {name: [] for name in completion}
    scored = reordered = 0
    for run in sorted(runs, key=lambda run: (run.start, run.id)):
        while prior is not None and prior.end <= run.start:
            history.add(prior)
            prior = next(finished, None)
        history.confirm(run.start)
        priorities = {name: history.priority(name) for name in PHASES}
        historical = sorted(PHASES, key=lambda name: (-priorities[name], name))
        counts = Counter(priorities.values())
        tied = tuple(name for name in historical if counts[priorities[name]] > 1)
        scores = hints(run.domains, tied) if hints and run.domains and tied and slots < len(PHASES) else {}
        scored += bool(scores)
        jev = sorted(historical, key=lambda name: (-priorities[name], -scores.get(name, 0), name))
        reordered += jev != historical
        for kind, order in (("inventory", PHASES), ("historical", historical), ("jev", jev)):
            end, failure = schedule(run.phases, order, slots)
            completion[kind].append(end)
            if failure is not None:
                first_failure[kind].append(failure)
    return {
        "runs": len(runs),
        "runner_slots": slots,
        "runner_seconds": sum(sample.seconds for run in runs for sample in run.phases.values()),
        "runs_with_actionable_failures": len(first_failure["inventory"]),
        "unclassified_phase_results": sum(sample.result == "unknown" for run in runs for sample in run.phases.values()),
        "jev_scored_runs": scored,
        "jev_reordered_runs": reordered,
        "per_order": {
            name: {
                "median_finish_seconds": median(completion[name]),
                "median_first_actionable_failure_seconds": median(first_failure[name]) if first_failure[name] else None,
            }
            for name in completion
        },
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("history", type=Path, help="local JSON with completed browser phase observations")
    parser.add_argument("--slots", type=int, choices=range(1, len(PHASES) + 1), default=2)
    parser.add_argument("--jev-cache", type=Path, help="load compatible Jev responses from this local directory")
    parser.add_argument("--jev-live", action="store_true", help="fill cache misses using TYPESAFE_API_KEY")
    args = parser.parse_args()
    if args.jev_live and args.jev_cache is None:
        parser.error("--jev-live requires --jev-cache")
    token = os.environ.get("TYPESAFE_API_KEY") if args.jev_live else None
    if args.jev_live and not token:
        print("ci/replay.py: TYPESAFE_API_KEY is unavailable. Reading cached hints only.", file=sys.stderr)

    @cache
    def relevance(domains, tied):
        if args.jev_cache is None:
            return {}
        representatives: dict[str, str] = {}
        for phase in tied:
            description = PHASE_DESCRIPTIONS.get(phase)
            if description is None:
                return {}
            representatives.setdefault(description, phase)
        descriptions = {phase: description for description, phase in representatives.items()}
        hints = scores(args.jev_cache, token, domains, descriptions)
        return {phase: hints[representatives[PHASE_DESCRIPTIONS[phase]]] for phase in tied} if hints else {}

    try:
        result = replay(load(args.history), args.slots, relevance if args.jev_cache else None)
    except (OSError, RecursionError, TypeError, ValueError) as error:
        print(f"ci/replay.py: {error}", file=sys.stderr)
        return 2
    print(json.dumps(result, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
