"""Tests for CI's local browser priority replay."""

import json
import tempfile
import unittest
from datetime import UTC, datetime, timedelta
from pathlib import Path

from replay import PHASES, History, Run, Sample, load, replay, schedule


def run(ident, minute, failed=None, duration=100, confirmation_delay=15):
    start = datetime(2026, 12, 1, tzinfo=UTC) + timedelta(minutes=minute)
    return Run(
        ident,
        start,
        start + timedelta(minutes=15),
        ("loam",),
        {
            name: Sample(duration, "actionable", start + timedelta(minutes=confirmation_delay))
            if name == failed
            else Sample(duration, "pass")
            for name in PHASES
        },
    )


class ReplayTest(unittest.TestCase):
    def test_scheduler_observes_slots_and_uses_earliest_finished_failure(self):
        phases = {"slow": Sample(20, "actionable"), "quick": Sample(2, "actionable"), "pass": Sample(1, "pass")}
        self.assertEqual(schedule(phases, phases, 2), (20, 2))
        self.assertEqual(schedule(phases, phases, 1), (23, 20))

    def test_historical_priority_uses_completed_prior_runs(self):
        target = "browser-proofs-4"
        train = run(1, 0, target)
        overlapping = run(2, 5, target)
        after = run(3, 30, target)
        cold = replay([train, overlapping], 1)
        self.assertGreater(cold["per_order"]["historical"]["median_first_actionable_failure_seconds"], 100)
        # With completed evidence the last slot in inventory becomes the first.
        warm = replay([train, after, run(4, 40, target)], 1)
        self.assertGreater(warm["per_order"]["inventory"]["median_first_actionable_failure_seconds"], 100)
        self.assertLess(
            warm["per_order"]["historical"]["median_first_actionable_failure_seconds"],
            warm["per_order"]["inventory"]["median_first_actionable_failure_seconds"],
        )
        self.assertEqual(warm["runner_seconds"], 1800)

    def test_actionable_labels_enter_only_after_confirmation(self):
        target = "browser-proofs-4"
        sample = run(1, 0, target, confirmation_delay=90)
        history = History()
        history.add(sample)
        history.confirm(sample.end)
        self.assertEqual(history.failed[target], 0)
        history.confirm(sample.start + timedelta(minutes=90))
        self.assertEqual(history.failed[target], 1)

    def test_hints_can_break_ties_without_changing_required_phases(self):
        target = "browser-proofs-4"
        sample = run(1, 0, target)
        result = replay([sample], 1, lambda domains, tied: {name: int(name == target) for name in tied})
        self.assertEqual(result["jev_scored_runs"], 1)
        self.assertEqual(result["jev_reordered_runs"], 1)
        rows = result["per_order"]
        self.assertEqual(rows["jev"]["median_first_actionable_failure_seconds"], 100)
        self.assertEqual(rows["historical"]["median_finish_seconds"], rows["jev"]["median_finish_seconds"])
        parallel = replay([sample], len(PHASES), lambda *_: self.fail("all phases start immediately"))
        self.assertEqual(parallel["jev_scored_runs"], 0)

    def test_load_rejects_partial_and_duplicate_runs(self):
        sample = run(123, 0)
        row = {
            "id": sample.id,
            "start": sample.start.isoformat(),
            "end": sample.end.isoformat(),
            "domains": sample.domains,
            "phases": {
                name: {"seconds": phase.seconds, "result": phase.result} for name, phase in sample.phases.items()
            },
        }
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "history.json"
            path.write_text(json.dumps([row]))
            self.assertEqual(load(path), [sample])
            path.write_text(json.dumps([row, row]))
            with self.assertRaisesRegex(ValueError, "unique"):
                load(path)
            row["phases"].pop("browser")
            path.write_text(json.dumps([row]))
            with self.assertRaisesRegex(ValueError, "all browser phases"):
                load(path)
