"""ci/plan.py, which selects the groups a run needs, for infrastructure-check."""

import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import plan as PLAN

ROOT = Path(__file__).resolve().parents[1]

INTO_DEV = {"pull_request": {"base": {"ref": "dev"}}}
# Development validation never fuzzes.
DEVELOPMENT = [name for name in PLAN.GROUP_NAMES if name != "fuzz"]


def select(event_name, ref, event, paths):
    """The planned group names and validation scope."""
    groups, scope = PLAN.plan(event_name, ref, event, paths)
    return [group["name"] for group in groups], scope


class PlanTest(unittest.TestCase):
    def test_full_qualification_never_uses_paths(self):
        for event, ref, payload in (
            ("push", "refs/heads/main", {}),
            ("push", "refs/heads/dev", {}),
            ("schedule", "refs/heads/main", {}),
            ("workflow_dispatch", "refs/heads/dev", {}),
            ("pull_request", "refs/pull/7/merge", {"pull_request": {"base": {"ref": "main"}}}),
        ):
            with self.subTest(event=event):
                self.assertEqual(select(event, ref, payload, ["README.md"]), (list(PLAN.GROUP_NAMES), PLAN.FULL))

    def test_development_selects_consumers_and_fails_closed(self):
        cases = [
            (["CONTRIBUTING.md", "docs/shipped.md"], ["source"], PLAN.SOURCE),
            (["src/loam/core/mod.zig"], ["source", "core", "runtime", "tls", "shipped", "browser"], PLAN.DEVELOPMENT),
            (
                ["bindings/python/glowcap/__init__.py"],
                ["source", "core", "runtime", "tls", "shipped", "bindings", "interop", "transports"],
                PLAN.DEVELOPMENT,
            ),
            (
                ["conformance/goblins-peer/peer.rkt"],
                ["source", "core", "runtime", "tls", "shipped", "interop", "transports"],
                PLAN.DEVELOPMENT,
            ),
            (["apps/rooms/lib/peer.ts"], DEVELOPMENT, PLAN.DEVELOPMENT),
            (["bindings/rust/src/lib.rs"], DEVELOPMENT, PLAN.DEVELOPMENT),
            (["bindings/proofs/scenario.ts"], DEVELOPMENT, PLAN.DEVELOPMENT),
            (["bindings/ts/host.ts"], DEVELOPMENT, PLAN.DEVELOPMENT),
            (["src/ocapn/session.zig"], DEVELOPMENT, PLAN.DEVELOPMENT),
            (["src/c_abi/shared/archive_pin.zig"], DEVELOPMENT, PLAN.DEVELOPMENT),
            ([".github/workflows/check.yml"], list(PLAN.GROUP_NAMES), PLAN.FULL),
            ([".agents/skills/work/bin/glowcap-dev"], list(PLAN.GROUP_NAMES), PLAN.FULL),
            (["build.zig.zon"], list(PLAN.GROUP_NAMES), PLAN.FULL),
            (["test/driver/fuzz_test.zig"], list(PLAN.GROUP_NAMES), PLAN.FULL),
            (["an-unclassified-file"], list(PLAN.GROUP_NAMES), PLAN.FULL),
            (None, list(PLAN.GROUP_NAMES), PLAN.FULL),
            ([], ["source"], PLAN.SOURCE),
        ]
        for paths, selected, scope in cases:
            with self.subTest(paths=paths):
                self.assertEqual(select("pull_request", "refs/pull/7/merge", INTO_DEV, paths), (selected, scope))
        self.assertEqual(
            select(
                "pull_request", "refs/pull/7/merge", INTO_DEV, ["src/loam/core/mod.zig", "bindings/rust/src/lib.rs"]
            ),
            (DEVELOPMENT, PLAN.DEVELOPMENT),
        )

    def test_ready_dev_stack_tip_runs_full_validation(self):
        def scope(position, size, target="dev", paths=("README.md",), *, draft=False):
            stack = {"base": {"ref": target}, "position": position, "size": size}
            event = {"pull_request": {"base": {"ref": "topic"}, "stack": stack, "draft": draft}}
            return select("pull_request", "refs/pull/7/merge", event, paths)

        self.assertEqual(scope(1, 2, paths=["src/root.zig"]), (["source"], PLAN.SOURCE))
        full = (list(PLAN.GROUP_NAMES), PLAN.FULL)
        self.assertEqual(scope(2, 2, draft=True), (["source"], PLAN.DRAFT))
        self.assertEqual(scope(2, 2), full)
        self.assertEqual(scope(2, 2, "main", draft=True), full)
        self.assertEqual(scope(2, 2, paths=None, draft=True), full)
        self.assertEqual(scope(3, 2, draft=True), full)
        self.assertEqual(scope(1, 2, "main"), full)
        self.assertEqual(scope(1, 2, paths=None), full)
        self.assertEqual(scope(None, 2), full)
        self.assertEqual(scope(0, 2), full)

    def test_prose_and_drafts_only_schedule_source_checks(self):
        draft = {"pull_request": {"base": {"ref": "topic/parent"}, "draft": True}}
        ready = {"pull_request": {"base": {"ref": "topic/parent"}, "draft": False}}
        phase = [{"name": "source", "phases": ["source"], "shards": []}]
        paths = [".agents/README.md", "docs/shipped.md", "bench/rooms/session-costs.md"]
        self.assertEqual(PLAN.plan("pull_request", "refs/pull/7/merge", INTO_DEV, paths), (phase, PLAN.SOURCE))
        paths = ["apps/rooms/lib/peer.ts"]
        self.assertEqual(PLAN.plan("pull_request", "refs/pull/7/merge", draft, paths), (phase, PLAN.DRAFT))
        draft_to_dev = {"pull_request": {"base": {"ref": "dev"}, "draft": True}}
        self.assertEqual(PLAN.plan("pull_request", "refs/pull/7/merge", draft_to_dev, paths), (phase, PLAN.DRAFT))
        groups, scope = PLAN.plan("pull_request", "refs/pull/7/merge", ready, paths)
        self.assertEqual(scope, PLAN.DEVELOPMENT)
        self.assertEqual([group["name"] for group in groups], DEVELOPMENT)
        for event, candidate_paths in (
            (draft, None),
            ({"pull_request": {"base": {"ref": "main"}, "draft": True}}, paths),
        ):
            groups, scope = PLAN.plan("pull_request", "refs/pull/7/merge", event, candidate_paths)
            self.assertEqual(scope, PLAN.FULL)
            self.assertEqual([group["name"] for group in groups], list(PLAN.GROUP_NAMES))

    def test_rooms_bot_docs_that_the_binary_tests_read_keep_product_checks(self):
        docs = set()
        for source in (ROOT / "apps/rooms/rust/product/src").rglob("*.rs"):
            for path in re.findall(r'include_str!\("([^"\n]+\.md)"\)', source.read_text()):
                docs.add((source.parent / path).resolve().relative_to(ROOT).as_posix())
        self.assertIn("docs/rooms/bot.md", docs)
        for path in docs:
            with self.subTest(path=path):
                groups, _ = select("pull_request", "refs/pull/7/merge", INTO_DEV, [path])
                self.assertIn("runtime", groups)

    def test_rooms_process_inputs_use_the_owning_runtime_phase(self):
        paths = ["apps/rooms/rust/product/tests/session_process/attached.rs", "docs/rooms/bot.md"]
        for inputs in ([paths[0]], [paths[1]], paths):
            with self.subTest(inputs=inputs):
                groups, scope = PLAN.plan("pull_request", "refs/pull/7/merge", INTO_DEV, inputs)
                self.assertEqual(scope, PLAN.ROOMS_PROCESS)
                self.assertEqual([group["name"] for group in groups], ["source", "runtime"])
                self.assertEqual(groups[1], {"name": "runtime", "phases": ["rooms-process"], "shards": []})
        self.assertEqual(
            PLAN.phases(next(group for group in PLAN.GROUPS if group.name == "runtime"), "schedule", None), ["runtime"]
        )
        other = ["apps/rooms/rust/product/src/bin/rooms-bot/install.rs"]
        self.assertEqual(
            select("pull_request", "refs/pull/7/merge", INTO_DEV, paths + other), (DEVELOPMENT, PLAN.DEVELOPMENT)
        )

    def planned_phases(self, paths):
        groups, _ = PLAN.plan("pull_request", "refs/pull/7/merge", INTO_DEV, paths)
        return {phase for group in groups for phase in group["phases"]}

    def test_rooms_rust_sources_plan_a_phase_that_lints_them(self):
        commands = {
            phase: [command for _, command in gates] for group in PLAN.GROUPS for phase, gates in group.phases.items()
        }
        self.assertIn("zig build runtime-check-build -Doptimize=safe", commands["runtime"])
        lints = {
            phase
            for phase, found in commands.items()
            if any("rooms-rust-lint" in command or "runtime-check-build" in command for command in found)
        }
        self.assertTrue(any("rooms-rust-fmt-check" in command for command in commands["rooms-process"]))
        sources = sorted(
            path.relative_to(ROOT).as_posix()
            for path in (ROOT / "apps/rooms/rust").rglob("*.rs")
            if "target" not in path.relative_to(ROOT / "apps/rooms/rust").parts
        )
        self.assertIn("apps/rooms/rust/product/tests/bot_process/turns.rs", sources)
        self.assertIn("apps/rooms/rust/product/tests/bot_process/main.rs", sources)
        for path in sources:
            with self.subTest(path=path):
                planned = self.planned_phases([path])
                self.assertTrue(lints & planned, "no planned phase lints it")

    def test_docs_that_infrastructure_tests_open_run_infrastructure(self):
        opened = set()
        for directory in ("ci", "tools", "tools/build", "tools/gen", "tools/check"):
            for test in (ROOT / directory).glob("*_test.py"):
                if test.name == "plan_test.py":
                    continue
                for line in test.read_text().splitlines():
                    if "ROOT" in line or line.startswith("DOCS"):
                        opened.update(re.findall(r'"([A-Za-z0-9_./-]+\.md)"', line))
        opened = {path for path in opened if (ROOT / path).is_file()}
        self.assertTrue({"CHANGELOG.md", "docs/maintaining.md", "docs/build-steps.md"} <= opened)
        for path in sorted(opened):
            with self.subTest(path=path):
                self.assertIn("infrastructure", self.planned_phases([path]))

    def test_site_pages_run_their_browser_checks_without_the_rooms_browser_suite(self):
        paths = ["site/content/rooms/start.smd", "CONTRIBUTING.md"]
        groups, scope = PLAN.plan("pull_request", "refs/pull/7/merge", INTO_DEV, paths)
        self.assertEqual(scope, PLAN.SITE_CONTENT)
        self.assertEqual(
            groups,
            [
                {"name": "source", "phases": ["source"], "shards": []},
                {"name": "browser", "phases": ["site-content"], "shards": []},
            ],
        )
        browser = next(group for group in PLAN.GROUPS if group.name == "browser")
        proof = ("gate", "zig build site-render-check site-tabs-check")
        self.assertIn(proof, browser.phases["site-content"])
        self.assertIn(proof, browser.phases["browser"])
        self.assertNotIn("site-content", PLAN.phases(browser, "schedule", None))

        mixed = [*paths, "bindings/python/glowcap/__init__.py"]
        groups, scope = PLAN.plan("pull_request", "refs/pull/7/merge", INTO_DEV, mixed)
        self.assertEqual(scope, PLAN.DEVELOPMENT)
        self.assertIn("browser", [group["name"] for group in groups])
        self.assertIn("interop", [group["name"] for group in groups])

    def test_independent_input_consumers_compose_without_the_broader_groups(self):
        paths = ["site/content/rooms/start.smd", "docs/rooms/bot.md", "CONTRIBUTING.md"]
        planned = PLAN.plan("pull_request", "refs/pull/7/merge", INTO_DEV, paths)
        groups, scope = planned
        self.assertEqual(scope, PLAN.FOCUSED)
        self.assertEqual(
            {group["name"]: group["phases"] for group in groups},
            {"source": ["source"], "runtime": ["rooms-process"], "browser": ["site-content"]},
        )
        self.assertEqual(PLAN.plan("pull_request", "refs/pull/7/merge", INTO_DEV, paths[::-1]), planned)
        self.assertEqual(
            select("pull_request", "refs/pull/7/merge", INTO_DEV, [*paths, "system/unknown.md"])[1], PLAN.FULL
        )

    def test_guides_consumed_by_infrastructure_run_all_their_owning_phases(self):
        paths = ["site/content/cli.smd", "site/content/bindings/browser.smd", "README.md"]
        groups, scope = PLAN.plan("pull_request", "refs/pull/7/merge", INTO_DEV, paths)
        self.assertEqual(scope, PLAN.FOCUSED)
        self.assertEqual(
            {group["name"]: group["phases"] for group in groups},
            {"source": ["source", "infrastructure"], "browser": ["site-content"]},
        )
        self.assertEqual(
            select("pull_request", "refs/pull/7/merge", INTO_DEV, ["README.md"]), (["source"], PLAN.FOCUSED)
        )

    def test_product_guides_keep_infrastructure_without_all_product_groups(self):
        paths = ["apps/rooms/web/deploy/backup.md", "bindings/rust/README.md"]
        groups, scope = PLAN.plan("pull_request", "refs/pull/7/merge", INTO_DEV, paths)
        self.assertEqual(scope, PLAN.DEVELOPMENT)
        source = next(group for group in groups if group["name"] == "source")
        self.assertIn("infrastructure", source["phases"])
        self.assertNotIn("browser", {group["name"] for group in groups})
        self.assertEqual(select("pull_request", "refs/pull/7/merge", INTO_DEV, ["ci/README.md"])[1], PLAN.SOURCE)

    def test_every_bend_model_selects_verification_and_inventory(self):
        expected = {"source", "infrastructure", "bend-proofs"}
        for model in [*ROOT.glob("test/**/*.bend"), ROOT / "test/new/another.bend"]:
            path = model.relative_to(ROOT).as_posix()
            groups, scope = PLAN.plan("pull_request", "refs/pull/7/merge", INTO_DEV, [path])
            self.assertEqual(scope, PLAN.FOCUSED, path)
            self.assertEqual([g["name"] for g in groups], ["source"], path)
            self.assertCountEqual(groups[0]["phases"], expected, path)
        mixed = ["test/rooms/answer_write_laws/LAWS.bend", "src/ocapn/session.zig"]
        self.assertTrue(expected | {"core", "runtime"} <= self.planned_phases(mixed))

    def test_a_change_plans_a_nightly_phase_only_for_its_owners(self):
        ordinary = ["src/ocapn/session.zig"]

        def phases(event, paths):
            groups, _ = PLAN.plan(event, "refs/pull/7/merge", INTO_DEV, paths)
            return {phase for group in groups for phase in group["phases"]}

        self.assertIn("goblins-live", phases("pull_request", ordinary))
        for phase, owners in PLAN.NIGHTLY.items():
            self.assertNotIn(phase, phases("pull_request", ordinary))
            for owner in owners:
                with self.subTest(phase=phase, owner=owner):
                    path = owner + "x" if owner.endswith("/") else owner
                    self.assertIn(phase, phases("pull_request", [path]))
            self.assertIn(phase, phases("pull_request", None), "unknown paths run everything")
            for event in ("schedule", "workflow_dispatch"):
                self.assertIn(phase, phases(event, ordinary))
        pushed, scope = PLAN.plan("push", "refs/heads/dev", {}, ordinary)
        self.assertEqual(scope, PLAN.FULL)
        self.assertTrue(PLAN.NIGHTLY.keys().isdisjoint(phase for group in pushed for phase in group["phases"]))
        for group in PLAN.GROUPS:
            self.assertTrue(PLAN.phases(group, "push", []), "a group keeps a phase on every run")

    def test_diff_includes_deletions_and_both_sides_of_renames(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)

            def git(*args):
                return subprocess.check_output(
                    ["git", "-c", "commit.gpgsign=false", *args], cwd=root, stderr=subprocess.DEVNULL, text=True
                ).strip()

            git("init", "-q")
            git("config", "user.name", "CI fixture")
            git("config", "user.email", "ci@example.invalid")
            (root / "source.zig").write_text("fixture\n")
            (root / "delete.zig").write_text("delete\n")
            git("add", ".")
            git("commit", "-qm", "base")
            base = git("rev-parse", "HEAD")
            git("mv", "source.zig", "README.md")
            git("rm", "delete.zig")
            git("commit", "-qm", "rename and delete")
            git("update-ref", "refs/remotes/origin/main", base)
            for event in ({"before": "1" * 40}, {"pull_request": {"base": {"sha": base}}}):
                paths = PLAN.changed_paths(event, root)
                self.assertEqual(set(paths), {"source.zig", "README.md", "delete.zig"})
                self.assertEqual(select("pull_request", "refs/pull/7/merge", INTO_DEV, paths)[1], PLAN.FULL)
            for base in ("", "0" * 40, "1" * 40, "--help"):
                self.assertIsNone(PLAN.changed_paths({"pull_request": {"base": {"sha": base}}}, root))
            git("update-ref", "-d", "refs/remotes/origin/main")
            self.assertIsNone(PLAN.changed_paths({"before": "1" * 40}, root))
            self.assertIsNone(PLAN.changed_paths({}, root), "a scheduled or requested run has no range")

    def test_docs_followup_keeps_the_pull_requests_code_coverage(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)

            def git(*args):
                return subprocess.check_output(
                    ["git", "-c", "commit.gpgsign=false", *args], cwd=root, stderr=subprocess.DEVNULL, text=True
                ).strip()

            git("init", "-q")
            git("config", "user.name", "CI fixture")
            git("config", "user.email", "ci@example.invalid")
            (root / "README.md").write_text("base\n")
            git("add", "README.md")
            git("commit", "-qm", "base")
            base = git("rev-parse", "HEAD")
            peer = root / "conformance/goblins-peer/peer.rkt"
            peer.parent.mkdir(parents=True)
            peer.write_text("fixture\n")
            git("add", "conformance/goblins-peer/peer.rkt")
            git("commit", "-qm", "code change")
            before = git("rev-parse", "HEAD")
            (root / "README.md").write_text("follow-up docs\n")
            git("add", "README.md")
            git("commit", "-qm", "docs followup")

            event = {"before": before, "pull_request": {"base": {"ref": "dev", "sha": base}}}
            paths = PLAN.changed_paths(event, root)
            self.assertEqual(set(paths), {"README.md", "conformance/goblins-peer/peer.rkt"})
            groups, scope = select("pull_request", "refs/pull/7/merge", event, paths)
            self.assertIn("interop", groups)
            self.assertIn("transports", groups)
            self.assertEqual(scope, PLAN.DEVELOPMENT)
            git("update-ref", "refs/remotes/origin/main", base)
            pushed = PLAN.changed_paths({"before": before}, root)
            self.assertEqual(pushed, paths, "a dev push covers what earlier unpromoted pushes changed")
            later = git("commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "later")
            for main in ("HEAD", later):
                with self.subTest(main=main):
                    git("update-ref", "refs/remotes/origin/main", main)
                    self.assertIsNone(PLAN.changed_paths({"before": before}, root), "a promoted push runs every phase")
            stack = {"base": {"ref": "dev", "sha": base}, "position": 2, "size": 2}
            stacked = {"pull_request": {"base": {"sha": before}, "stack": stack}}
            self.assertEqual(PLAN.changed_paths(stacked, root), paths)
            for metadata in ({}, {"sha": ""}, {"sha": "--help"}, {"sha": "0" * 40}, {"sha": "1" * 40}):
                with self.subTest(base=metadata):
                    event["pull_request"]["base"] = metadata
                    self.assertIsNone(PLAN.changed_paths(event, root))
            del event["pull_request"]["base"]
            self.assertIsNone(PLAN.changed_paths(event, root))

    def test_actions_output_from_an_unrelated_working_directory(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "event.json").write_text("{}")
            env = dict(
                os.environ,
                GITHUB_EVENT_PATH=str(root / "event.json"),
                GITHUB_EVENT_NAME="workflow_dispatch",
                GITHUB_REF="refs/heads/dev",
                GITHUB_OUTPUT=str(root / "output"),
                GITHUB_STEP_SUMMARY=str(root / "summary"),
            )
            subprocess.run([sys.executable, str(ROOT / "ci/plan.py")], cwd=root, env=env, check=True)
            values = dict(line.split("=", 1) for line in (root / "output").read_text().splitlines())
            groups = json.loads(values["groups"])
            self.assertEqual([group["name"] for group in groups], list(PLAN.GROUP_NAMES))
            for rendered, group in zip(groups, PLAN.GROUPS, strict=True):
                self.assertEqual(
                    rendered,
                    {
                        "name": group.name,
                        "phases": [phase for phase in group.phases if phase not in PLAN.FOCUSED_PHASES],
                        "shards": list(range(1, group.shards + 1)),
                    },
                )
            self.assertEqual(values["scope"], PLAN.FULL)
            self.assertIn("**full**", (root / "summary").read_text())
