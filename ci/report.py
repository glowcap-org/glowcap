"""Finish check.yml with one qualification result and linked job diagnostics.

Actions' needs results decide success. Every dependency must succeed, with
one planned exception for the omitted macOS job in a Linux-only run.
Job details only enrich the summary. The workflow supplies VALIDATION_NEEDS,
the Actions run identity and its read-only token.
"""

import json
import os
import subprocess
import sys
from datetime import datetime
from pathlib import Path

from plan import DEVELOPMENT, DRAFT, FOCUSED, FULL, LINUX_ONLY, ROOMS_PROCESS, SITE_CONTENT, SOURCE

LABELS = {
    FULL: "Full validation",
    DEVELOPMENT: "Selected checks",
    DRAFT: "Draft checks",
    SOURCE: "Source checks",
    ROOMS_PROCESS: "Rooms process checks",
    SITE_CONTENT: "Site content checks",
    FOCUSED: "Focused checks",
}


def scope_of(needs):
    return needs.get("plan", {}).get("outputs", {}).get("scope")


def mismatches(needs):
    linux_only = scope_of(needs) in LINUX_ONLY
    for name, need in needs.items():
        result = need.get("result", "missing")
        expected = "skipped" if linux_only and name in {"macos-runtime", "swift"} else "success"
        if result != expected:
            yield name, result, expected


def qualification(needs):
    return scope_of(needs) in LABELS and not any(mismatches(needs))


def cell(value):
    return str(value).replace("|", "\\|").replace("\n", " ")


def timestamp(value):
    if not isinstance(value, str):
        return None
    try:
        result = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None
    return result if result.tzinfo else None


def render_jobs(jobs):
    lines = []
    failures = []
    timings = []
    unassigned = 0
    malformed = False
    for job in jobs:
        if not isinstance(job, dict):
            malformed = True
            continue
        conclusion = job.get("conclusion")
        if conclusion in (None, "skipped"):
            continue
        name, url = job.get("name"), job.get("html_url")
        if not isinstance(name, str) or not isinstance(url, str):
            malformed = True
            continue
        link = f"[{cell(name)}]({url})"
        if conclusion in ("failure", "cancelled", "timed_out"):
            failures.append(f"- {link}: {conclusion}")
        if not job.get("runner_id"):
            if conclusion == "cancelled":
                unassigned += 1
            continue
        start = timestamp(job.get("started_at"))
        end = timestamp(job.get("completed_at"))
        if start is None or end is None or start > end:
            malformed = True
            continue
        created = timestamp(job.get("created_at"))
        if created is None or created > start:
            malformed |= job.get("created_at") is not None
            created = None
        timings.append((created, start, end, link))
    if failures:
        lines.extend(["", "### Jobs requiring attention", "", *failures])
    if unassigned:
        lines.extend(["", f"Jobs cancelled before runner assignment totaled {unassigned}."])
    if timings:
        durations = [(int((end - start).total_seconds()), link) for _, start, end, link in timings]
        runner_minutes = sum(seconds for seconds, _ in durations) / 60
        lines.extend(["", f"Completed jobs used {runner_minutes:.1f} runner-minutes in total."])
        queues = [(start - created).total_seconds() for created, start, _, _ in timings if created is not None]
        if queues:
            lines.append(f"Observed queues totaled {sum(queues) / 60:.1f} minutes from job creation to runner start.")
        first = min(created or start for created, start, _, _ in timings)
        last = max(end for _, _, end, _ in timings)
        span = (last - first).total_seconds() / 60
        lines.append(f"Jobs with measured runner time spanned {span:.1f} minutes in this attempt.")
        lines.extend(["", "### Longest completed jobs", "", "| Job | Seconds |", "| --- | ---: |"])
        for seconds, link in sorted(durations, key=lambda item: item[0], reverse=True)[:5]:
            lines.append(f"| {link} | {seconds} |")
    if malformed:
        lines.extend(["", "Job details unavailable for malformed records. Other job details are shown above."])
    return lines


def render(needs, jobs, warning=None):
    passed = qualification(needs)
    label = LABELS.get(scope_of(needs), "Validation")
    lines = [f"## {label} {'passed' if passed else 'failed'}", "", "| Dependency | Result |", "| --- | --- |"]
    for name, need in needs.items():
        lines.append(f"| {name} | {cell(need.get('result', 'missing'))} |")
    lines.extend(render_jobs(jobs))
    if warning:
        lines.extend(["", f"Job details unavailable: {cell(warning)}. Dependency results above remain authoritative."])
    lines.extend(["", "Release archives and container images require the separate release rehearsal.", ""])
    return "\n".join(lines)


def main():
    needs = json.loads(os.environ["VALIDATION_NEEDS"])
    try:
        repository = os.environ["GITHUB_REPOSITORY"]
        run = os.environ["GITHUB_RUN_ID"]
        attempt = os.environ["GITHUB_RUN_ATTEMPT"]
        response = subprocess.run(
            [
                "gh",
                "api",
                "--paginate",
                "--slurp",
                f"repos/{repository}/actions/runs/{run}/attempts/{attempt}/jobs?per_page=100",
            ],
            capture_output=True,
            text=True,
            check=True,
            timeout=20,
        )
        jobs = [job for page in json.loads(response.stdout) for job in page["jobs"]]
        details = render(needs, jobs)
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError) as error:
        details = render(needs, [], type(error).__name__)
    summary = f"Commit: `{os.environ['GITHUB_SHA']}`\n\n" + details
    with Path(os.environ["GITHUB_STEP_SUMMARY"]).open("a") as output:
        output.write(summary)
    print(summary)
    if not qualification(needs):
        if scope_of(needs) not in LABELS:
            print("::error::The plan did not provide a recognized validation scope", file=sys.stderr)
        for name, result, expected in mismatches(needs):
            print(f"::error::Validation dependency {name} ended as {result}. Expected {expected}.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
