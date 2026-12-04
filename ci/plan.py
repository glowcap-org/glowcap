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

FULL = "full"
DEVELOPMENT = "development"
DRAFT = "draft"
SOURCE = "source"
ROOMS_PROCESS = "rooms-process"
SITE_CONTENT = "site-content"
SOURCE_PHASES = {"source": ("source",)}
FOCUSED = {
    DRAFT: SOURCE_PHASES,
    SOURCE: SOURCE_PHASES,
    ROOMS_PROCESS: SOURCE_PHASES | {"runtime": (ROOMS_PROCESS,)},
    SITE_CONTENT: SOURCE_PHASES | {"browser": (SITE_CONTENT,)},
}
LINUX_ONLY = frozenset(FOCUSED)
PROSE_FILES = {"AGENTS.md", "CHANGELOG.md", "CONTRIBUTING.md", "README.md"}
PROSE_DIRECTORIES = (".agents/", "bench/", "docs/")
# The Rooms bot's tests read the guide to check rights and stored failure names.
ROOMS_BOT_GUIDE = "docs/rooms/bot.md"
ROOMS_PROCESS_TESTS = ("apps/rooms/rust/product/tests/bot_process", "apps/rooms/rust/product/tests/session_process")


def is_prose(path):
    return path != ROOMS_BOT_GUIDE and (
        path in PROSE_FILES or (path.startswith(PROSE_DIRECTORIES) and path.endswith(".md"))
    )


def is_rooms_process_input(path):
    return path == ROOMS_BOT_GUIDE or any(
        path == stem + ".rs" or path.startswith(stem + "/") for stem in ROOMS_PROCESS_TESTS
    )


def is_site_content(path):
    return path.startswith("site/content/") and path.endswith(".smd")


def select(event_name, ref, event, paths):
    """Return group names and the validation scope that owns their result.

    Bounded mutation fuzzing runs only in full validation."""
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
        return list(GROUP_NAMES), FULL
    if event_name == "pull_request":
        # Drafts get source feedback while ready PRs get the product runners.
        # Ready for review drives an independent validation run.
        if pull.get("draft") is True and base:
            return list(FOCUSED[DRAFT]), DRAFT
        changed = [path for path in paths if not is_prose(path)]
        if not changed:
            return list(FOCUSED[SOURCE]), SOURCE
        if all(is_rooms_process_input(path) for path in changed):
            return list(FOCUSED[ROOMS_PROCESS]), ROOMS_PROCESS
        if all(is_site_content(path) for path in changed):
            return list(FOCUSED[SITE_CONTENT]), SITE_CONTENT
    selected = {"source", "core", "runtime", "tls", "shipped"}
    for path in paths:
        if is_site_content(path):
            selected.add("browser")
        if path.endswith((".md", ".smd")):
            continue
        if path.endswith("/fuzz_test.zig"):
            return list(GROUP_NAMES), FULL
        if path.startswith(("src/loam/", "test/loam/")):
            selected.add("browser")
        elif path.startswith(("bindings/python/", "bindings/racket/")):
            selected.update(("bindings", "interop", "transports"))
        elif path.startswith("conformance/"):
            selected.update(("interop", "transports"))
        elif path.startswith(("src/", "test/", "apps/", "bindings/")):
            selected.update(GROUP_NAMES)
        else:
            # Build graph, CI, dependencies, and unclassified paths reach
            # everything, the fuzz search included.
            return list(GROUP_NAMES), FULL
    ordered = [name for name in GROUP_NAMES if name in selected and name != "fuzz"]
    return ordered, DEVELOPMENT


def phases(group, event_name, paths):
    """The group's phases this run needs.

    A nightly phase runs at night, on request, when the changed paths are
    unknown, and when one of them belongs to the phase's owners."""
    defaults = [phase for phase in group.phases if phase not in FOCUSED_PHASES]
    if event_name in ("schedule", "workflow_dispatch") or paths is None:
        return defaults
    return [
        phase for phase in defaults if phase not in NIGHTLY or any(path.startswith(NIGHTLY[phase]) for path in paths)
    ]


def plan(event_name, ref, event, paths):
    """Return check.yml's matrix rows and validation scope."""
    selected, scope = select(event_name, ref, event, paths)
    if scope in LINUX_ONLY:
        focused = [{"name": name, "phases": list(names), "shards": []} for name, names in FOCUSED[scope].items()]
        return focused, scope
    groups = [
        {"name": group.name, "phases": phases(group, event_name, paths), "shards": list(range(1, group.shards + 1))}
        for group in GROUPS
        if group.name in selected
    ]
    return groups, scope


def changed_paths(event, cwd):
    # A follow-up cancels the prior PR run, so it must cover the whole PR.
    if "pull_request" in event:
        base = event["pull_request"].get("base", {}).get("sha", "")
    else:
        base = event.get("before", "")
    if not re.fullmatch(r"[0-9a-f]{40}", base) or base == "0" * 40:
        return None
    try:
        result = subprocess.run(
            ["git", "diff", "--name-only", "--no-renames", "-z", base, "HEAD", "--"],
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
    groups, scope = plan(os.environ["GITHUB_EVENT_NAME"], os.environ["GITHUB_REF"], event, changed_paths(event, root))
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        output.write(f"groups={json.dumps(groups)}\nscope={scope}\n")
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
        summary.write(f"Validation: **{scope}**\n\n")
        summary.write("| Group | Build jobs | Test phases |\n| --- | ---: | --- |\n")
        for group in groups:
            summary.write(f"| {group['name']} | {len(group['shards'])} | {', '.join(group['phases'])} |\n")
        if scope == DRAFT:
            summary.write("\nMark this pull request ready for review to run its selected validation.\n")
        elif scope not in LINUX_ONLY:
            summary.write("\nmacOS runs separately.\n")


if __name__ == "__main__":
    main()
