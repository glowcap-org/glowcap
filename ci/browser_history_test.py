"""Normalize GitHub job records for the local browser replay."""

import json
import unittest
from typing import Any
from unittest import mock

import browser_history
from browser_history import PHASES, phase_observations
from inputs import changed_domains


def matrix():
    jobs: list[dict[str, Any]] = [{"name": "linux (browser) / build (1)", "conclusion": "success"}]
    for phase in PHASES:
        jobs.append(
            {
                "name": f"linux (browser) / test ({phase})",
                "runner_id": 1,
                "started_at": "2026-12-04T15:00:00Z",
                "completed_at": "2026-12-04T15:01:00Z",
                "steps": [{"name": "Run the phase", "conclusion": "success"}],
            }
        )
    return jobs


class BrowserHistoryTest(unittest.TestCase):
    def test_failed_or_unassigned_job_is_not_an_actionable_label(self):
        jobs = matrix()
        jobs[1]["steps"][0]["conclusion"] = "failure"
        phases, end = phase_observations(jobs) or self.fail("complete cohort")
        self.assertEqual(phases[PHASES[0]], {"seconds": 60, "result": "unknown"})
        self.assertEqual(end.isoformat(), "2026-12-04T15:01:00+00:00")
        jobs[1]["runner_id"] = 0
        self.assertIsNone(phase_observations(jobs))

    def test_export_reads_streamed_jobs_from_the_first_attempt(self):
        response = "\n".join(json.dumps(job) for job in matrix())
        run = {"databaseId": 21, "createdAt": "2026-12-04T14:00:00Z", "headSha": "a" * 40}
        with mock.patch.object(browser_history, "github", return_value=response) as api:
            with mock.patch.object(browser_history, "domains_at_head", return_value=["loam"]):
                row = browser_history.collect(run)
        self.assertIsNotNone(row)
        assert row is not None
        self.assertEqual(row["domains"], ["loam"])
        self.assertEqual(set(row["phases"]), set(PHASES))
        api.assert_called_once_with(
            "api",
            "--paginate",
            "--jq",
            ".jobs[]",
            "repos/glowcap-org/glowcap/actions/runs/21/attempts/1/jobs?per_page=100",
        )

    def test_a_run_is_labelled_by_what_its_own_commit_changed(self):
        head = "a" * 40
        with mock.patch.object(browser_history, "paths_between", return_value=["src/loam/core/mod.zig"]) as between:
            self.assertEqual(browser_history.domains_at_head(head), sorted(changed_domains(["src/loam/core/mod.zig"])))
        between.assert_called_once_with(f"{head}^1", head, browser_history.ROOT)

    def test_rejects_incomplete_or_duplicate_matrices_and_failed_shared_build(self):
        jobs = matrix()
        self.assertIsNone(phase_observations(jobs[:-1]))
        self.assertIsNone(phase_observations([*jobs, jobs[-1]]))
        jobs[0]["conclusion"] = "failure"
        self.assertIsNone(phase_observations(jobs))
