"""check.yml and the group workflow it calls, for infrastructure-check.

Read from the workflows as YAML: which events run what, which jobs the one
required result waits for, what every workflow grants and keeps, that every
transfer is bounded and each required one retried, and when compile state is
reused. A fact the YAML states once is not copied here: the tests hold the
policies every file meets and what the predicates select. The gate runner
(gates_test) and the state script (state_test) have their own tests, and
workflow_audit_test holds every workflow to the static audit.
"""

import json
import re
import subprocess
import sys
import unittest

from report_test import PASS, report_run
from workflows import ROOT, WORKFLOWS, jobs, selected, step, text, value, workflow

CHECK = ".github/workflows/check.yml"
GROUP = ".github/workflows/check-group.yml"
IMAGE = ".github/workflows/devcontainer-image.yml"
SUITE_JOBS = ("plan", "gates", "macos-runtime", "scheduled-fuzz")
TRANSFER = re.compile(r"actions/(upload-artifact|download-artifact|cache(/restore|/save)?)@")
COMPOSITES = tuple(str(path.relative_to(ROOT)) for path in sorted(ROOT.glob(".github/actions/*/action.yml")))
# The jobs of a pull-request workflow that write, and the one reason each may:
# the image is published only by the trusted job, which a pull request skips,
# and the audit uploads its findings to code scanning.
WRITERS = {(CHECK, "image"): {"packages"}, (CHECK, "workflows"): {"security-events"}, (IMAGE, "trusted"): {"packages"}}


def every_job():
    """(workflow path, job name, job) for every job of every workflow."""
    for path in sorted(WORKFLOWS.glob("*.yml")):
        relative = str(path.relative_to(ROOT))
        for name, job in jobs(relative).items():
            yield relative, name, job


def every_step():
    """(file path, owner name, step) for every step of every workflow and composite action."""
    for path, name, job in every_job():
        for found in job.get("steps", ()):
            yield path, name, found
    for path in COMPOSITES:
        for found in workflow(path)["runs"]["steps"]:
            yield path, "runs", found


def read_only(permissions, writes=()):
    """True when a permissions block grants nothing beyond reading, except the scopes allowed to write."""
    if permissions is None:
        return True  # The workflow's own block applies.
    return isinstance(permissions, dict) and all(
        level in ("read", "none") or scope in writes for scope, level in permissions.items()
    )


class EventsTest(unittest.TestCase):
    def test_events_select_full_validation_or_the_fuzz_search(self):
        found = jobs(CHECK)
        for event, base, expected in [
            ("push", "", (True, True, True, False)),
            ("pull_request", "dev", (True, True, True, False)),
            ("pull_request", "main", (True, True, True, False)),
            ("schedule", "", (True, True, True, True)),
            ("workflow_dispatch", "", (True, True, True, False)),
        ]:
            context = {"event_name": event, "base_ref": base, "event": {"inputs": {"suite": "check"}}}
            with self.subTest(event=event, base=base):
                planned = {"needs": {"plan": {"outputs": {"scope": "full"}}}}
                self.assertEqual(
                    tuple(selected(found[name].get("if"), context, context=planned) for name in SUITE_JOBS), expected
                )
        fuzz = {"event_name": "workflow_dispatch", "event": {"inputs": {"suite": "fuzz"}}}
        self.assertEqual(
            tuple(selected(found[name].get("if"), fuzz, context={"needs": {}}) for name in SUITE_JOBS),
            (False, False, False, True),
        )
        group = workflow(CHECK)["concurrency"]["group"]
        self.assertIn("${{ github.event.inputs.suite || 'check' }}", group, "a fuzz run cancels no check run")
        cancels = workflow(CHECK)["concurrency"]["cancel-in-progress"]
        for event in ("push", "pull_request", "schedule", "workflow_dispatch"):
            with self.subTest(event=event):
                survives = not selected(cancels, {"event_name": event})
                self.assertEqual(survives, event == "push", "only a dev push run survives a newer run")
        self.assertEqual(
            found["gates"]["if"].removeprefix("!cancelled() && (").removesuffix(")").strip(), found["plan"]["if"]
        )

    def test_main_is_never_revalidated(self):
        for path in (CHECK, ".github/workflows/agent-tools.yml"):
            with self.subTest(workflow=path):
                self.assertEqual(workflow(path)["on"]["push"]["branches"], ["dev"])

    def test_draft_events_and_scopes_control_qualification(self):
        events = workflow(CHECK)["on"]["pull_request"]["types"]
        self.assertCountEqual(
            events, ["opened", "reopened", "synchronize", "ready_for_review", "converted_to_draft", "edited", "closed"]
        )
        found = jobs(CHECK)
        for job in ("macos-runtime", "swift"):
            self.assertCountEqual(found[job]["needs"], ["plan", "sources"])
            self.assertIn(job, found["gates"]["needs"])
        self.assertEqual(found["swift"]["runs-on"], "macos-26")
        for scope, macos, check in (
            ("full", True, "gates"),
            ("development", True, "dev-gates"),
            ("source", False, "dev-gates"),
            ("rooms-process", False, "dev-gates"),
            ("site-content", False, "dev-gates"),
            ("focused", False, "dev-gates"),
            ("draft", False, "draft-checks"),
        ):
            with self.subTest(scope=scope):
                planned = {"needs": {"plan": {"outputs": {"scope": scope}}}}
                for job in ("macos-runtime", "swift"):
                    self.assertEqual(selected(found[job]["if"], context=planned), macos)
                self.assertEqual(value(found["gates"]["name"], context=planned), check)
                self.assertEqual(value(found["macos-runtime"]["name"]), "macos-runtime")

    def test_closing_a_pull_request_only_cancels_the_run_in_flight(self):
        found = jobs(CHECK)
        context = {
            "workflow": "check",
            "event_name": "pull_request",
            "run_id": "100",
            "run_attempt": "1",
            "event": {"action": "closed", "changes": {}, "pull_request": {"number": 7}},
        }
        skipped = {"needs": {"plan": {"outputs": {"scope": ""}}}}
        ran = {}

        def runs(name):
            """A job runs when its own condition holds and every job it needs ran."""
            if name not in ran:
                needs = found[name].get("needs", [])
                needs = [needs] if isinstance(needs, str) else needs
                ran[name] = selected(found[name].get("if"), context, context=skipped) and all(map(runs, needs))
            return ran[name]

        self.assertEqual([name for name in found if runs(name)], [], "a closed event runs no job")
        key = workflow(CHECK)["concurrency"]["group"]

        def group_name(github):
            return re.sub(r"\$\{\{.*?\}\}", lambda expression: str(value(expression[0], github)), key)

        synchronize = {**context, "event": {"action": "synchronize", "changes": {}, "pull_request": {"number": 7}}}
        self.assertEqual(group_name(context), group_name(synchronize), "closing joins the pull request's group")
        self.assertTrue(selected(workflow(CHECK)["concurrency"]["cancel-in-progress"], context))

    def test_retarget_uses_the_pr_group_and_metadata_edits_cannot_replace_its_checks(self):
        found = jobs(CHECK)
        key = workflow(CHECK)["concurrency"]["group"]

        def event(action, changes, attempt="1", *, draft=False):
            return {
                "workflow": "check",
                "event_name": "pull_request",
                "run_id": "100",
                "run_attempt": attempt,
                "event": {"action": action, "changes": changes, "pull_request": {"number": 7, "draft": draft}},
            }

        def group_name(context):
            return re.sub(r"\$\{\{.*?\}\}", lambda expression: str(value(expression[0], context)), key)

        retarget = event("edited", {"base": {"ref": {"from": "previous"}}})
        metadata = event("edited", {"title": {"from": "previous"}})
        self.assertEqual(group_name(retarget), group_name(event("synchronize", {})))
        self.assertNotEqual(group_name(retarget), group_name(metadata))
        ready = event("ready_for_review", {})
        opening = event("opened", {}, draft=True)
        self.assertNotEqual(group_name(ready), group_name(opening))
        self.assertEqual(group_name(opening), group_name(event("synchronize", {}, draft=True)))
        self.assertEqual(group_name(ready), group_name(event("converted_to_draft", {}, draft=True)))
        self.assertEqual(group_name(ready), group_name(event("closed", {}, draft=True)))
        stale_retry = event("opened", {}, attempt="2")
        self.assertEqual(group_name(ready), group_name(retarget))
        self.assertNotEqual(group_name(ready), group_name(stale_retry))
        self.assertTrue(selected(found["plan"]["if"], stale_retry))
        for name in ("plan", "workflows", "dependencies", "gates"):
            self.assertTrue(selected(found[name]["if"], retarget), name)
            self.assertFalse(selected(found[name]["if"], metadata), name)
        self.assertEqual(value(found["gates"]["name"], metadata, context={"needs": {}}), "metadata-edit")
        self.assertEqual(value(found["macos-runtime"]["name"], metadata), "metadata-edit-macos")

    def test_the_aggregate_requires_every_validation_job(self):
        found = jobs(CHECK)
        aggregate = found["gates"]
        for event in ("push", "pull_request", "schedule", "workflow_dispatch"):
            context = {"event_name": event, "ref": "refs/heads/dev", "event": {"inputs": {"suite": "check"}}}
            planned = {"needs": PASS}
            running = [
                name
                for name, job in found.items()
                if name not in ("gates", "scheduled-fuzz") and selected(job.get("if"), context, context=planned)
            ]
            with self.subTest(event=event):
                self.assertCountEqual(aggregate["needs"], running)
        self.assertCountEqual(PASS, aggregate["needs"], "exercise the actual required jobs")
        pull_request = {"event_name": "pull_request", "event": {"action": "synchronize"}}
        self.assertTrue(selected(aggregate["if"], pull_request, success=False))
        self.assertFalse(selected(aggregate["if"], pull_request, success=False, cancelled=True))
        verdict = step(aggregate, "Summarize and require validation")
        self.assertEqual(verdict["env"]["VALIDATION_NEEDS"], "${{ toJSON(needs) }}")
        ran, _, _ = report_run(PASS, command=verdict["run"])
        self.assertEqual(ran.returncode, 0, ran.stderr)
        for name in PASS:
            ran, _, _ = report_run({**PASS, name: {"result": "failure"}}, command=verdict["run"])
            self.assertNotEqual(ran.returncode, 0, name)

    def test_dependency_comparison_runs_only_on_pull_requests(self):
        review = jobs(CHECK)["dependencies"]
        for event in ("push", "pull_request", "schedule", "workflow_dispatch"):
            context = {"event_name": event, "event": {"inputs": {"suite": "check"}}}
            with self.subTest(event=event):
                self.assertTrue(selected(review.get("if"), context))
                for action in review["steps"]:
                    self.assertEqual(selected(action.get("if"), context), event == "pull_request")
        fuzz = {"event_name": "workflow_dispatch", "event": {"inputs": {"suite": "fuzz"}}}
        self.assertFalse(selected(review.get("if"), fuzz))

    def test_only_a_trusted_push_publishes_the_image(self):
        events = workflow(IMAGE)["on"]
        self.assertEqual(list(events), ["workflow_call"])
        found = jobs(IMAGE)
        for event, ref, trusted in [
            ("push", "refs/heads/dev", True),
            ("push", "refs/heads/main", True),
            ("pull_request", "refs/heads/dev", False),
            ("pull_request", "refs/pull/7/merge", False),
            ("workflow_dispatch", "refs/heads/topic", False),
        ]:
            context = {"event_name": event, "ref": ref}
            self.assertEqual(selected(found["trusted"].get("if"), context), trusted)
            self.assertEqual(selected(found["readonly"].get("if"), context), not trusted)
        self.assertEqual(found["trusted"]["permissions"]["packages"], "write")
        self.assertEqual(found["readonly"]["permissions"]["packages"], "read")
        for publish in ("", "yes", "TRUE"):
            with self.subTest(publish=publish):
                refused = subprocess.run(
                    [sys.executable, "ci/image.py", "prepare", "--publish", publish, "--start", "false"],
                    cwd=ROOT,
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(
                    refused.returncode, 2, "anything but the literal true or false is refused before any effect"
                )
                self.assertIn("argument --publish: invalid choice", refused.stderr)


class PolicyTest(unittest.TestCase):
    """What every workflow file meets, read from all of them."""

    def test_pull_request_workflows_run_on_read_only_tokens(self):
        triggered = [path for path in sorted(WORKFLOWS.glob("*.yml")) if "pull_request" in workflow(path)["on"]]
        self.assertTrue(triggered)
        for path in triggered:
            relative = str(path.relative_to(ROOT))
            called = [job["uses"] for job in jobs(relative).values() if job.get("uses", "").startswith("./")]
            for name in (relative, *(uses.removeprefix("./") for uses in called)):
                document = workflow(name)
                with self.subTest(workflow=name):
                    self.assertNotIn("pull_request_target", document["on"])
                    self.assertNotIn("secrets.", text(name))
                    self.assertTrue(read_only(document.get("permissions")))
                    for job_name, job in document["jobs"].items():
                        self.assertTrue(read_only(job.get("permissions"), WRITERS.get((name, job_name), ())), job_name)
                        self.assertNotIn("self-hosted", json.dumps(job))
        for permissions, allowed in (
            ({"actions": "read", "contents": "read"}, True),
            ({"actions": "write", "contents": "read"}, False),
            ({"contents": "write"}, False),
            ("write-all", False),
            ("${{ inputs.permissions }}", False),
        ):
            with self.subTest(permissions=permissions):
                self.assertEqual(read_only(permissions), allowed)

    def test_every_checkout_leaves_no_credentials(self):
        # zizmor refuses a checkout that leaves the setting out, and accepts an explicit true.
        checkouts = [found for _, _, found in every_step() if found.get("uses", "").startswith("actions/checkout@")]
        self.assertTrue(checkouts)
        for checkout in checkouts:
            self.assertIs(checkout["with"]["persist-credentials"], False)

    def test_every_linux_job_restores_the_same_zig_packages(self):
        restores = [found["with"] for _, _, found in every_step() if found.get("name") == "Restore Linux Zig packages"]
        self.assertGreater(len(restores), 2)
        for restore in restores:
            self.assertEqual(restore, restores[0])

    def test_every_matrix_reports_every_leg(self):
        strategies = [job["strategy"] for _, _, job in every_job() if "strategy" in job]
        self.assertTrue(strategies)
        for strategy in strategies:
            self.assertIs(strategy["fail-fast"], False)

    def test_every_artifact_step_is_exact(self):
        uploads = downloads = 0
        for path, owner, found in every_step():
            uses, options = found.get("uses", ""), found.get("with", {})
            with self.subTest(path=path, step=found.get("name", uses)):
                if uses.startswith("actions/upload-artifact@"):
                    uploads += 1
                    self.assertEqual(options["if-no-files-found"], "error", "an upload with nothing to send fails")
                if uses.startswith("actions/download-artifact@") and "pattern" in options:
                    downloads += 1
                    # A pattern says where its matches land: together at the
                    # path, or each under its own artifact's name.
                    self.assertIs(type(options["merge-multiple"]), bool)
        self.assertTrue(uploads and downloads)

    def test_consumers_of_the_prepared_image_never_publish(self):
        consumers = 0
        for path, name, job in every_job():
            if path == IMAGE:
                continue
            for found in job.get("steps", ()):
                if found.get("uses") == "./.github/actions/image":
                    consumers += 1
                    with self.subTest(workflow=path, job=name):
                        self.assertNotIn("publish", found.get("with", {}))
                        self.assertEqual(job.get("permissions", workflow(path)["permissions"])["packages"], "read")
        self.assertGreater(consumers, 0)


class TransferTest(unittest.TestCase):
    def test_group_jobs_reclaim_disk_and_stage_the_image_before_starting_it(self):
        consumers = 0
        for job in jobs(GROUP).values():
            declared = job["steps"]
            start = 0
            for index, item in enumerate(declared):
                if item.get("uses", "").startswith("actions/checkout@"):
                    start = index
                if item.get("uses") != "./.github/actions/start":
                    continue
                consumers += 1
                preceding = declared[start:index]
                reclaim = [i for i, other in enumerate(preceding) if other.get("run") == "python3 ci/image.py reclaim"]
                images = [
                    i for i, other in enumerate(preceding) if other.get("with", {}).get("name") == "devcontainer-image"
                ]
                self.assertEqual(len(reclaim), 1)
                self.assertEqual(len(images), 2, "stage the image, with one bounded retry, before startup")
                self.assertLess(reclaim[0], images[0])
                for archive, successful in (("true", True), ("false", True), ("true", False)):
                    self.assertEqual(
                        selected(
                            preceding[images[0]]["if"], context={"inputs": {"archive": archive}}, success=successful
                        ),
                        archive == "true" and successful,
                    )
        self.assertEqual(consumers, 2)

    def test_transfers_have_step_deadlines(self):
        found = []
        for path, owner, item in every_step():
            if TRANSFER.match(item.get("uses", "")):
                found.append(item)
                with self.subTest(path=path, name=item.get("name", item["uses"])):
                    self.assertNotEqual(owner, "runs", "transfer deadlines belong to workflow steps, not composites")
                    # Downloads are bounded by what they carry at the slowest
                    # runner rate measured: the 1.62 GB image took 255 s, the
                    # largest group's 4.7 GB compiled state took over five
                    # minutes, and the release collects every image and every
                    # host's archives of its run. Every other transfer finishes
                    # in seconds.
                    with_ = item.get("with", {})
                    collects_a_run = with_.get("pattern") in ("rooms-image-*", "archives-*")
                    if with_.get("name") == "devcontainer-image" or collects_a_run:
                        ceiling = 10
                    elif with_.get("pattern", "").startswith("state-"):
                        ceiling = 12
                    else:
                        ceiling = 5
                    budget = item.get("timeout-minutes")
                    self.assertIs(type(budget), int)
                    self.assertGreater(budget, 0)
                    self.assertLessEqual(budget, ceiling)
        self.assertTrue(found, "no transfer declarations were read")

    def test_required_handoffs_retry_identical_inputs_without_hiding_failure(self):
        pairs = []
        for path, _, job in every_job():
            declared = job.get("steps", [])
            for index, first in enumerate(declared):
                if first.get("continue-on-error") is not True or "-artifact@" not in first.get("uses", ""):
                    continue
                retry = declared[index + 1]
                pairs.append(first)
                with self.subTest(workflow=path, transfer=first.get("name")):
                    self.assertEqual(retry["uses"], first["uses"])
                    self.assertEqual(retry["with"], first["with"])
                    self.assertIsNot(
                        retry.get("continue-on-error"), True, "the final transfer attempt must fail the job"
                    )
                    self.assertIn("id", first)
                    for outcome in ("success", "failure", "cancelled", "skipped"):
                        inputs = {"archive": "true"}
                        prepared = {"archive": "true"}
                        context = {
                            "inputs": inputs,
                            "needs": {"build": {"result": "success"}},
                            "steps": {
                                "prepare": {"outputs": prepared},
                                "fetch": {"outcome": "success"},
                                first["id"]: {"outcome": outcome},
                            },
                        }
                        for cancelled in (False, True):
                            self.assertEqual(
                                selected(retry["if"], context=context, success=not cancelled, cancelled=cancelled),
                                outcome == "failure" and not cancelled,
                            )
                        if first.get("id") == "hand" and outcome == "failure":
                            self.assertTrue(
                                selected(retry["if"], context=context, success=False),
                                "a compile failure must not suppress its state handoff retry",
                            )
                    if first["with"].get("name") == "devcontainer-image":
                        inputs["archive"] = "false"
                        prepared["archive"] = "false"
                        self.assertFalse(selected(first["if"], context=context))
        self.assertTrue(
            any(item["with"].get("name") == "devcontainer-image" for item in pairs),
            "the unpublished image needs a bounded handoff too",
        )


class GroupTest(unittest.TestCase):
    def test_phase_artifacts_keep_each_attempt_readable(self):
        test = jobs(GROUP)["test"]
        for name in ("Keep the evidence record", "Keep a fuzzer finding"):
            artifact = step(test, name)["with"]
            self.assertTrue(artifact["name"].endswith("-${{ matrix.phase }}-${{ github.run_attempt }}"))
            self.assertFalse(artifact.get("overwrite", False))

    def test_every_job_that_builds_fetches_dependencies_first(self):
        builders = 0
        for path, name, job in every_job():
            scripts = [found.get("run", "") for found in job.get("steps", ())]
            building = [
                i for i, script in enumerate(scripts) if re.search(r"zig build|ci/gates\.py (run|compile)", script)
            ]
            if building:
                builders += 1
                fetching = [i for i, script in enumerate(scripts) if "ci/gates.py fetch" in script]
                with self.subTest(workflow=path, job=name):
                    self.assertTrue(
                        fetching and fetching[0] < building[0], "a bounded, retried fetch precedes the build"
                    )
        self.assertGreater(builders, 2)

    def test_a_job_that_builds_the_site_fetches_its_packages_first(self):
        builders = 0
        for path, name, job in every_job():
            scripts = [found.get("run", "") for found in job.get("steps", ())]
            if any(re.search(r"zig build site\b", script) for script in scripts):
                builders += 1
                with self.subTest(workflow=path, job=name):
                    self.assertTrue(any("ci/gates.py fetch --site" in script for script in scripts))
        self.assertGreater(builders, 0)

    def test_linux_groups_share_the_prepared_packages_across_shards(self):
        check = jobs(CHECK)
        self.assertIn("sources", check["linux"]["needs"])
        source = step(check["sources"], "Restore Linux Zig packages")["with"]
        fetch = step(check["sources"], "Fetch pinned Zig dependencies")["run"]
        self.assertTrue(fetch.endswith("ci/gates.py fetch --site"), "one group builds the site")
        for manifest in ("'build.zig.zon'", "'site/build.zig.zon'"):
            self.assertIn(manifest, source["key"])
        for job in jobs(GROUP).values():
            self.assertEqual(step(job, "Restore Linux Zig packages")["with"], source)
            self.assertTrue(step(job, "Fetch pinned Zig dependencies")["run"].endswith("ci/gates.py fetch --site"))
            self.assertNotIn(source["path"], step(job, "Restore dependency downloads")["with"]["path"])
        self.assertEqual(
            step(jobs(".github/workflows/pages.yml")["build"], "Restore Linux Zig packages")["with"], source
        )

    def test_generated_lockfiles_cannot_change_the_download_key_at_save(self):
        build = jobs(GROUP)["build"]
        restore = step(build, "Restore dependency downloads")
        save = step(build, "Save dependency downloads")
        self.assertEqual(save["with"]["key"], "${{ steps." + restore["id"] + ".outputs.cache-primary-key }}")

    def test_a_group_compiles_in_shards_then_runs_each_phase(self):
        found = jobs(GROUP)
        build, test = found["build"], found["test"]
        for shards, expected in (("[]", False), ("[1]", True), ("[1, 2]", True)):
            self.assertEqual(selected(build["if"], context={"inputs": {"shards": shards}}), expected)
        for job, stamp in ((build, "python3 ci/state.py stamp"), (test, "python3 ci/state.py stamp --handoff")):
            self.assertIn(stamp, [item.get("run") for item in job["steps"]])
        # The phases run after a failed compile, so one run names every failure in a group.
        for result, expected in (("success", True), ("failure", True), ("skipped", True), ("cancelled", False)):
            self.assertEqual(selected(test["if"], context={"needs": {"build": {"result": result}}}), expected)
        self.assertFalse(selected(test["if"], context={"needs": {"build": {"result": "success"}}}, cancelled=True))

    def test_pull_requests_reuse_compile_state_and_everything_else_builds_cold(self):
        build = jobs(GROUP)["build"]
        for name, expected in (
            ("Restore build state", {"pull_request"}),
            ("Bound the restored build state", {"pull_request"}),
            ("Save build state", {"push", "schedule", "workflow_dispatch"}),
        ):
            for event in ("pull_request", "push", "schedule", "workflow_dispatch"):
                with self.subTest(step=name, event=event):
                    allowed = selected(
                        step(build, name)["if"],
                        {"event_name": event},
                        context={"steps": {"fetch": {"outcome": "success"}}},
                    )
                    self.assertEqual(allowed, event in expected)
            self.assertFalse(selected(step(build, name)["if"], {"event_name": "pull_request"}, cancelled=True))
        # The state key names the run, so a restore falls back to the shard's
        # newest state and an unrelated manifest edit keeps it.
        restore = step(build, "Restore build state")["with"]
        self.assertTrue(restore["key"].startswith(restore["restore-keys"]))
        self.assertNotIn("hashFiles", restore["key"])
        self.assertTrue(restore["key"].endswith("${{ github.run_id }}-${{ github.run_attempt }}"))


if __name__ == "__main__":
    unittest.main()
