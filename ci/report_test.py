"""ci/report.py, the one required result, against its needs payload and a stub Actions API."""

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

from workflows import ROOT

PASS: dict[str, dict[str, object]] = {
    name: {"result": "success"}
    for name in ("plan", "sources", "image", "linux", "macos-runtime", "swift", "workflows", "dependencies")
}
PASS["plan"]["outputs"] = {"scope": "full"}


def report_run(needs, *, jobs=(), api_status=0, command="python3 ci/report.py"):
    with tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        gh = directory / "gh"
        gh.write_text(
            "#!/usr/bin/env python3\nimport json,os,sys\n"
            'open(os.environ["API_CALL"], "w").write(json.dumps(sys.argv[1:]))\n'
            'print(os.environ["API_RESPONSE"])\nsys.exit(int(os.environ["API_STATUS"]))\n'
        )
        gh.chmod(0o755)
        summary = directory / "summary"
        call = directory / "call"
        env = dict(
            os.environ,
            PATH=str(directory) + os.pathsep + os.environ["PATH"],
            VALIDATION_NEEDS=json.dumps(needs),
            GITHUB_STEP_SUMMARY=str(summary),
            GITHUB_SHA="a" * 40,
            GITHUB_REPOSITORY="owner/project",
            GITHUB_RUN_ID="123",
            GITHUB_RUN_ATTEMPT="2",
            API_RESPONSE=json.dumps([{"jobs": list(jobs)}]),
            API_STATUS=str(api_status),
            API_CALL=str(call),
        )
        result = subprocess.run(["bash", "-ec", command], cwd=ROOT, env=env, capture_output=True, text=True, timeout=10)
        return result, summary.read_text() if summary.exists() else "", json.loads(call.read_text())


class ReportTest(unittest.TestCase):
    def test_every_dependency_is_required(self):
        result, summary, _ = report_run(PASS)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Full validation passed", summary)
        for name in PASS:
            for status in ("failure", "cancelled", "skipped", ""):
                with self.subTest(name=name, status=status):
                    result, summary, _ = report_run({**PASS, name: {"result": status}})
                    self.assertEqual(result.returncode, 1, result.stderr)
                    self.assertIn(f"Validation dependency {name}", result.stderr)
                    self.assertRegex(summary, r"(?m)^## .* failed$")
                    self.assertIn(f"| {name} | {status} |", summary)
        result, _, _ = report_run({})
        self.assertEqual(result.returncode, 1, "no dependencies is no validation")

    def test_selected_coverage_is_not_full_qualification(self):
        needs = {**PASS, "plan": {"result": "success", "outputs": {"scope": "development"}}}
        result, summary, _ = report_run(needs)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Selected checks passed", summary)
        self.assertNotIn("Full validation", summary)

    def test_linux_only_requires_every_selected_job(self):
        for scope, label in (
            ("draft", "Draft checks"),
            ("source", "Source checks"),
            ("rooms-process", "Rooms process checks"),
            ("site-content", "Site content checks"),
            ("focused", "Focused checks"),
        ):
            with self.subTest(scope=scope):
                needs = {
                    **PASS,
                    "plan": {"result": "success", "outputs": {"scope": scope}},
                    "macos-runtime": {"result": "skipped"},
                    "swift": {"result": "skipped"},
                }
                result, summary, _ = report_run(needs)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(f"{label} passed", summary)
                for job in set(needs) - {"plan", "macos-runtime", "swift"}:
                    result, _, _ = report_run({**needs, job: {"result": "skipped"}})
                    self.assertEqual(result.returncode, 1, job)
                result, _, _ = report_run({**needs, "macos-runtime": {"result": "cancelled"}})
                self.assertEqual(result.returncode, 1)
        result, _, _ = report_run({**PASS, "plan": {"result": "success", "outputs": {"scope": "unknown"}}})
        self.assertEqual(result.returncode, 1)

    def test_job_details_cannot_change_the_qualification_result(self):
        for status, expected in (("success", 0), ("failure", 1)):
            with self.subTest(status=status):
                result, summary, _ = report_run({**PASS, "linux": {"result": status}}, api_status=37)
                self.assertEqual(result.returncode, expected, result.stderr)
                self.assertIn("Job details unavailable", summary)
                self.assertIn(f"| linux | {status} |", summary)

    def test_malformed_optional_details_cannot_invalidate_a_pass(self):
        invalid_time = {
            "name": "finished build",
            "html_url": "https://github.com/owner/project/actions/runs/123/job/456",
            "conclusion": "success",
            "runner_id": 42,
            "started_at": "invalid date",
            "completed_at": "invalid date",
        }
        for job in ({"conclusion": "failure"}, invalid_time):
            with self.subTest(job=job):
                result, summary, _ = report_run(PASS, jobs=[job])
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("Full validation passed", summary)
                self.assertIn("Job details unavailable", summary)

    def test_links_failures_and_times_only_the_current_attempt(self):
        job_url = "https://github.com/owner/project/actions/runs/123/job/456"
        jobs = [
            {
                "name": "linux (runtime) / test (runtime)",
                "conclusion": "failure",
                "html_url": job_url,
                "runner_id": 42,
                "created_at": "2026-10-30T11:55:00Z",
                "started_at": "2026-10-30T12:00:00Z",
                "completed_at": "2026-10-30T12:02:00Z",
            },
            {"name": "gates", "conclusion": None, "started_at": None, "completed_at": None},
        ]
        result, summary, call = report_run({**PASS, "linux": {"result": "failure"}}, jobs=jobs)
        self.assertEqual(result.returncode, 1)
        self.assertIn("[linux (runtime) / test (runtime)](" + job_url + "): failure", summary)
        self.assertIn(" | 120 |", summary)
        self.assertIn("Completed jobs used 2.0 runner-minutes in total.", summary)
        self.assertIn("Observed queues totaled 5.0 minutes from job creation to runner start.", summary)
        self.assertIn("Jobs with measured runner time spanned 7.0 minutes in this attempt.", summary)
        self.assertEqual(
            call, ["api", "--paginate", "--slurp", "repos/owner/project/actions/runs/123/attempts/2/jobs?per_page=100"]
        )

    def test_unassigned_cancellation_and_bad_timestamps_leave_the_verdict_and_valid_data(self):
        jobs = [
            None,
            {
                "name": "unassigned build",
                "html_url": "https://github.com/owner/project/actions/runs/123/job/456",
                "conclusion": "cancelled",
                "runner_id": 0,
                "created_at": "2026-12-04T16:37:09Z",
                "started_at": "2026-12-04T16:37:09Z",
                "completed_at": "2026-12-04T17:23:09Z",
            },
            {
                "name": "assigned build",
                "html_url": "https://github.com/owner/project/actions/runs/123/job/457",
                "conclusion": "success",
                "runner_id": 42,
                "created_at": 42,
                "started_at": "2026-12-04T16:41:00Z",
                "completed_at": "2026-12-04T16:43:00Z",
            },
        ]
        result, summary, _ = report_run(PASS, jobs=jobs)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Full validation passed", summary)
        self.assertIn(
            "[unassigned build](https://github.com/owner/project/actions/runs/123/job/456): cancelled", summary
        )
        self.assertIn("Jobs cancelled before runner assignment totaled 1.", summary)
        self.assertIn("Job details unavailable for malformed records.", summary)
        self.assertIn("Completed jobs used 2.0 runner-minutes in total.", summary)
        self.assertIn("| [assigned build](https://github.com/owner/project/actions/runs/123/job/457) | 120 |", summary)
