"""Select the groups check.yml runs, from its event and the changed paths.

Called by the plan job at the checkout root, with complete history and the
standard Actions environment. No network access. Unknown paths or missing
diff history select full validation. Outputs go to GITHUB_OUTPUT and a
readable GITHUB_STEP_SUMMARY.
"""

import json
import os
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from groups import FOCUSED_PHASES, GROUP_NAMES, GROUPS, NIGHTLY
from inputs import DOMAINS, PHASE_GROUP, ROOMS_PROCESS, SITE_CONTENT, SOURCE, UNCLASSIFIED, changed_domains

FULL = "full"
DEVELOPMENT = "development"
DRAFT = "draft"
FOCUSED = "focused"
LINUX_ONLY = frozenset((DRAFT, SOURCE, ROOMS_PROCESS, SITE_CONTENT, FOCUSED))
BASELINE = {"source", "core", "runtime", "tls", "shipped"}


def owned_nightly_phases(paths):
    return tuple(phase for phase, owners in NIGHTLY.items() if any(path.startswith(owners) for path in paths))


def coverage(event_name, ref, event, paths):
    """Return the broad groups, focused phase IDs, and validation scope."""
    pull = event.get("pull_request", {})
    base = pull.get("base", {}).get("ref")
    # Dev supplies the exact commit's promotion evidence, which main reuses
    # after a fast-forward, so every dev push must run full validation. Keep
    # explicit validation on main full for recovery runs too.
    if (
        event_name in ("schedule", "workflow_dispatch")
        or ref in ("refs/heads/main", "refs/heads/dev")
        or base == "main"
        or paths is None
    ):
        return GROUP_NAMES, (), FULL
    if event_name == "pull_request" and pull.get("stack") is not None:
        match pull["stack"]:
            case {"base": {"ref": "dev"}, "position": position, "size": size} if (
                type(position) is int and type(size) is int and 1 <= position <= size
            ):
                if position < size:
                    return (), (SOURCE,), SOURCE
                if pull.get("draft") is True:
                    return (), (SOURCE,), DRAFT
        return GROUP_NAMES, (), FULL
    if event_name == "pull_request" and pull.get("draft") is True and base:
        # Ready for review drives an independent validation run.
        return (), (SOURCE,), DRAFT

    inputs = changed_domains(paths)
    if UNCLASSIFIED in inputs:
        return GROUP_NAMES, (), FULL
    domains = [domain for domain in DOMAINS if domain.name in inputs and domain.name != SOURCE]
    selected_phases = tuple(dict.fromkeys(phase for domain in domains for phase in domain.phases))
    if event_name == "pull_request" and all(domain.phases for domain in domains):
        # A focused input may also be a witness owned by a nightly phase.
        selected_phases = tuple(dict.fromkeys((*selected_phases, *owned_nightly_phases(paths))))
        scope = next(iter(selected_phases), SOURCE)
        if len(selected_phases) > 1 or scope not in LINUX_ONLY:
            scope = FOCUSED
        return (), (SOURCE, *selected_phases), scope

    selected = BASELINE | {name for domain in domains for name in domain.groups}
    selected.update(PHASE_GROUP[name] for name in selected_phases)
    return tuple(name for name in GROUP_NAMES if name in selected and name != "fuzz"), (), DEVELOPMENT


def phases(group, event_name, paths):
    """The group's phases this run needs.

    A nightly phase runs at night, on request, when the changed paths are
    unknown, and when one of them belongs to the phase's owners."""
    defaults = [phase for phase in group.phases if phase not in FOCUSED_PHASES]
    if event_name in ("schedule", "workflow_dispatch") or paths is None:
        return defaults
    owned = set(owned_nightly_phases(paths))
    return [phase for phase in defaults if phase not in NIGHTLY or phase in owned]


def plan(event_name, ref, event, paths):
    """Return check.yml's matrix rows and validation scope."""
    selected, focused, scope = coverage(event_name, ref, event, paths)
    if focused:
        by_group: dict[str, list[str]] = {}
        for name in focused:
            by_group.setdefault(PHASE_GROUP[name], []).append(name)
        return [{"name": name, "phases": names, "shards": []} for name, names in by_group.items()], scope
    groups = [
        {"name": group.name, "phases": phases(group, event_name, paths), "shards": list(range(1, group.shards + 1))}
        for group in GROUPS
        if group.name in selected
    ]
    return groups, scope


def changed_paths(event, cwd):
    # A follow-up cancels the prior PR run, so it must cover the whole PR.
    if "pull_request" in event:
        pull = event["pull_request"]
        # Include nightly witnesses owned by changes in earlier stack layers.
        target = pull if pull.get("stack") is None else pull["stack"]
        base = target.get("base", {}).get("sha", "")
        if not re.fullmatch(r"[0-9a-f]{40}", base) or base == "0" * 40:
            return None
    elif "before" in event:
        # A push to dev validates everything main lacks. A run that failed or
        # was replaced by a newer push leaves its commits to the next run. Once
        # main has the commit, a rerun can no longer tell what it held.
        main = "refs/remotes/origin/main"
        return None if holds(main, "HEAD", cwd) else paths_between(main, "HEAD", cwd)
    else:
        return None
    return paths_between(base, "HEAD", cwd)


def holds(branch, commit, cwd):
    """Whether the branch already has the commit. A branch Git cannot read holds nothing."""
    command = ["git", "merge-base", "--is-ancestor", commit, branch]
    return subprocess.run(command, cwd=cwd, capture_output=True, timeout=60).returncode == 0


def paths_between(base, head, cwd):
    """Every path that differs between two commits, or None when Git cannot compare them."""
    try:
        result = subprocess.run(
            ["git", "diff", "--name-only", "--no-renames", "-z", base, head, "--"],
            cwd=cwd,
            capture_output=True,
            check=True,
            timeout=60,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if not result.stdout:
        return []
    return result.stdout.decode("utf-8", errors="surrogateescape").rstrip("\0").split("\0")


def main():
    root = Path(__file__).resolve().parents[1]
    event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
    paths = changed_paths(event, root)
    groups, scope = plan(os.environ["GITHUB_EVENT_NAME"], os.environ["GITHUB_REF"], event, paths)
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        output.write(f"groups={json.dumps(groups)}\nscope={scope}\n")
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
        summary.write(f"Validation: **{scope}**\n\n")
        if paths:
            summary.write(f"Changed inputs: {', '.join(sorted(changed_domains(paths)))}\n\n")
        summary.write("| Group | Build jobs | Test phases |\n| --- | ---: | --- |\n")
        for group in groups:
            summary.write(f"| {group['name']} | {len(group['shards'])} | {', '.join(group['phases'])} |\n")
        if scope == DRAFT:
            summary.write("\nMark this pull request ready for review to run its selected validation.\n")
        elif scope not in LINUX_ONLY:
            summary.write("\nmacOS runs separately.\n")


if __name__ == "__main__":
    main()
