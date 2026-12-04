"""Export complete first-attempt browser phase observations from dev CI.

Use an authenticated `gh` from a Glowcap checkout. Output contains durations,
coarse input domains from available Git history, and pass or unknown labels.
A failed command leaves stdout empty. The replay accepts this JSON directly.
"""

import argparse
import json
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from inputs import changed_domains
from plan import changed_paths
from replay import PHASES, timestamp

REPOSITORY = "glowcap-org/glowcap"
ROOT = Path(__file__).resolve().parents[1]


def github(*args):
    response = subprocess.run(["gh", *args], cwd=ROOT, capture_output=True, text=True, check=True, timeout=30)
    return response.stdout


def phase_observations(jobs):
    names = {f"linux (browser) / test ({phase})": phase for phase in PHASES}
    if not any(job["name"] == "linux (browser) / build (1)" and job["conclusion"] == "success" for job in jobs):
        return None
    phases = {}
    completed = []
    for job in jobs:
        phase = names.get(job["name"])
        if phase is None or not job.get("runner_id"):
            continue
        test = next((step for step in job["steps"] if step["name"] == "Run the phase"), None)
        if test is None or test["conclusion"] not in {"success", "failure", "timed_out"}:
            continue
        start, end = timestamp(job["started_at"]), timestamp(job["completed_at"])
        elapsed = int((end - start).total_seconds())
        if elapsed <= 0 or phase in phases:
            return None
        phases[phase] = {"seconds": elapsed, "result": "pass" if test["conclusion"] == "success" else "unknown"}
        completed.append(end)
    return (phases, max(completed)) if phases.keys() == set(PHASES) else None


def domains_at_head(head):
    if not re.fullmatch(r"[0-9a-f]{40}", head):
        return []
    base = subprocess.run(
        ["git", "rev-parse", "--verify", f"{head}^1"], cwd=ROOT, capture_output=True, text=True, timeout=20
    )
    if base.returncode:
        return []
    paths = changed_paths({"before": base.stdout.strip()}, ROOT, head=head)
    return sorted(changed_domains(paths)) if paths is not None else []


def collect(run):
    run_id = run["databaseId"]
    if type(run_id) is not int or run_id <= 0:
        raise ValueError("GitHub returned an invalid run id")
    # jq emits each record on one line across all pages, including on gh
    # clients that predate --slurp.
    objects = github(
        "api", "--paginate", "--jq", ".jobs[]", f"repos/{REPOSITORY}/actions/runs/{run_id}/attempts/1/jobs?per_page=100"
    )
    observations = phase_observations([json.loads(line) for line in objects.splitlines()])
    if observations is None:
        return None
    phases, end = observations
    return {
        "id": run_id,
        "start": run["createdAt"],
        "end": end.isoformat(),
        "domains": domains_at_head(run["headSha"]),
        "phases": phases,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--limit", type=int, default=30, help="maximum recent dev runs to inspect (1–200)")
    args = parser.parse_args()
    if not 1 <= args.limit <= 200:
        parser.error("--limit must be 1–200")
    try:
        runs = json.loads(
            github(
                "run",
                "list",
                "--repo",
                REPOSITORY,
                "--workflow",
                "check.yml",
                "--branch",
                "dev",
                "--event",
                "push",
                "--status",
                "completed",
                "--limit",
                str(args.limit),
                "--json",
                "databaseId,headSha,createdAt",
            )
        )
        with ThreadPoolExecutor(max_workers=4) as pool:
            selected = [row for row in pool.map(collect, runs) if row is not None]
        if not selected:
            raise ValueError("no complete browser matrices in the sampled runs")
    except subprocess.CalledProcessError as error:
        detail = (error.stderr or "").strip().splitlines()
        print(f"ci/browser_history.py: {detail[0] if detail else error}", file=sys.stderr)
        return 2
    except (KeyError, OSError, RecursionError, subprocess.SubprocessError, TypeError, ValueError) as error:
        print(f"ci/browser_history.py: {error}", file=sys.stderr)
        return 2
    print(f"Exported {len(selected)} complete browser matrices from {len(runs)} dev runs.", file=sys.stderr)
    print(json.dumps(sorted(selected, key=lambda row: (row["start"], row["id"])), indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
