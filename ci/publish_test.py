"""publish.yml publishes registry packages only from a verified public release.

Read the workflow's own jobs: every registry job runs in its environment after
the contract job, with an OIDC token where the registry binds one and with the
catalog account's secrets for the Racket catalog, and the registry steps skip a
version the registry already holds, the crate's through ci/crate_publish.py.
A job that holds a token or a secret uploads and runs nothing else from outside
the repository. This does not reach a registry or GitHub runners.
"""

import json
import unittest

from workflows import jobs, load, run, step, text, workflow

PUBLISH = ".github/workflows/publish.yml"
RELEASE = ".github/workflows/release.yml"
REGISTRY_JOBS = {"pypi": "pypi", "crates-io": "crates-io", "jsr": "jsr", "racket": "racket"}
OIDC = {"contents": "read", "id-token": "write"}
# What runs beside each registry identity, in order.
UPLOADS = {
    "pypi": [
        "actions/checkout",
        "actions/download-artifact",
        "Require the distributions the build reported",
        "Publish to PyPI",
    ],
    "crates-io": [
        "actions/checkout",
        "./.github/actions/rust",
        "Authenticate as the crates.io trusted publisher",
        "Publish the crate",
    ],
    "jsr": ["actions/checkout", "./.github/actions/pins", "denoland/setup-deno", "Publish the workspace packages"],
    "racket": [
        "actions/checkout",
        "./.github/actions/pins",
        "actions/setup-python",
        "Read the newest public release for the catalog",
        "Point the catalog at the release's binding archive",
    ],
}
# The jobs that run code from outside the repository, and the upload each one serves.
UNPRIVILEGED = {
    "pypi-build": None,
    "pypi-install": "pypi",
    "crates-io-verify": None,
    "crates-io-install": "crates-io",
    "jsr-install": "jsr",
    "racket-install": "racket",
}
VALIDATE = ".github/workflows/validate-release.yml"


class PublishWorkflow(unittest.TestCase):
    def test_registry_jobs_follow_the_contract_in_their_environments(self):
        publish = workflow(PUBLISH)
        found = publish["jobs"]
        self.assertEqual(set(found), {"contract", *REGISTRY_JOBS, *UNPRIVILEGED})
        environments = load("tools/release-publishers.py").ENVIRONMENTS
        self.assertEqual(set(environments), set(REGISTRY_JOBS.values()), "the setup guide makes every environment")
        self.assertEqual(publish["permissions"], {"contents": "read"})
        self.assertIn("workflow_dispatch", publish["on"])
        for name, environment in REGISTRY_JOBS.items():
            job = found[name]
            with self.subTest(job=name):
                needed = [job["needs"]] if isinstance(job["needs"], str) else job["needs"]
                self.assertEqual(needed[0], "contract")
                self.assertEqual(job["environment"], environment)
                self.assertEqual(job["permissions"], {"contents": "read"} if name == "racket" else OIDC)
                checkouts = [item for item in job["steps"] if item.get("uses", "").startswith("actions/checkout@")]
                self.assertEqual(len(checkouts), 1)
        # Every job runs the commit the run was dispatched at, which the contract proves is the tag's.
        for name, job in found.items():
            for item in job["steps"]:
                if item.get("uses", "").startswith("actions/checkout@"):
                    with self.subTest(job=name):
                        self.assertEqual(item["with"], {"persist-credentials": False})
        contract = found["contract"]
        self.assertNotIn("id-token", json.dumps(contract))
        verify = run(contract, "Verify the public release behind the tag")
        self.assertEqual(verify, 'python3 ci/github_release.py published "$RELEASE_TAG"')
        # The tag is the ref the run was dispatched at, so no input can name another tree to judge the release.
        self.assertEqual(contract["if"], "github.ref_type == 'tag'")
        self.assertIsNone(publish["on"]["workflow_dispatch"])
        self.assertNotIn("inputs.", text(PUBLISH))

    def test_a_job_that_holds_a_registry_identity_only_uploads(self):
        found = jobs(PUBLISH)
        holders = {
            name
            for name, job in found.items()
            if "id-token" in job.get("permissions", {}) or "environment" in job or "secrets." in json.dumps(job)
        }
        self.assertEqual(holders, set(UPLOADS))
        for name, labels in UPLOADS.items():
            with self.subTest(job=name):
                steps = found[name]["steps"]
                self.assertEqual([item.get("name") or item["uses"].split("@")[0] for item in steps], labels)
        for name, upload in UNPRIVILEGED.items():
            job = found[name]
            with self.subTest(job=name):
                self.assertEqual(job["permissions"], {"contents": "read"})
                self.assertNotIn("environment", job)
                self.assertNotIn("secrets.", json.dumps(job))
                if upload is not None:
                    self.assertEqual(job["needs"], ["contract", upload])
                    language = {"pypi": "python", "crates-io": "rust", "jsr": "typescript", "racket": "racket"}[upload]
                    self.assertEqual(
                        run(job, "Install the published version in a fresh consumer"),
                        f'python3 tools/check/binding_packages.py --registry "$VERSION" {language}',
                    )

    def test_pypi_uploads_the_distributions_the_locked_build_reported(self):
        found = jobs(PUBLISH)
        build = found["pypi-build"]
        self.assertEqual(build["outputs"], {"archives": "${{ steps.built.outputs.archives }}"})
        script = run(build, "Build the distributions with the locked backend")
        self.assertIn("uv export --frozen --only-group build", script)
        self.assertIn("--require-hashes", script)
        self.assertEqual(step(build, "Report the distributions this job stores")["id"], "built")
        self.assertEqual(
            run(build, "Report the distributions this job stores"), "python3 ci/release_build.py report dist"
        )
        upload = found["pypi"]
        self.assertEqual(upload["needs"], ["contract", "pypi-build"])
        check = step(upload, "Require the distributions the build reported")
        self.assertEqual(check["run"], "python3 ci/release_build.py stored dist pypi-build")
        self.assertEqual(check["env"], {"STORED": "${{ toJSON(needs) }}"})
        stored = [
            item["with"] for item in build["steps"] if item.get("uses", "").startswith("actions/upload-artifact@")
        ]
        taken = [
            item["with"] for item in upload["steps"] if item.get("uses", "").startswith("actions/download-artifact@")
        ]
        self.assertEqual([item["name"] for item in stored], ["pypi-distributions"])
        self.assertEqual(taken, [{"name": "pypi-distributions", "path": "dist"}])
        self.assertEqual(found["crates-io"]["needs"], ["contract", "crates-io-verify"])

    def test_registry_steps_skip_a_version_the_registry_holds(self):
        found = jobs(PUBLISH)
        self.assertIs(step(found["pypi"], "Publish to PyPI")["with"]["skip-existing"], True)
        self.assertEqual(run(found["jsr"], "Publish the workspace packages"), "deno publish")
        source = text(PUBLISH)
        self.assertNotIn("--allow-dirty", source)
        self.assertNotIn("--dry-run", source)
        self.assertEqual(run(found["crates-io"], "Publish the crate"), "python3 ci/crate_publish.py")

    def test_the_racket_jobs_edit_then_install_from_the_catalog_one_version_at_a_time(self):
        found = jobs(PUBLISH)
        job = found["racket"]
        reader = found["racket-install"]
        self.assertNotIn("id-token", json.dumps(job))
        # Both hold the catalog's group and re-read the newest release inside it.
        for holder in (job, reader):
            self.assertEqual(
                holder["concurrency"], {"group": "publish-racket-catalog", "queue": "max", "cancel-in-progress": False}
            )
            newest = step(holder, "Read the newest public release for the catalog")
            self.assertEqual(newest["run"], "python3 ci/github_release.py version --newest")
            self.assertEqual(newest["id"], "newest")
        publish = step(job, "Point the catalog at the release's binding archive")
        self.assertEqual(publish["run"], 'python3 ci/racket_catalog.py publish "$RELEASE_TAG"')
        self.assertEqual(
            publish["env"],
            {
                "RELEASE_TAG": "${{ github.ref_name }}",
                "RACKET_CATALOG_EMAIL": "${{ secrets.RACKET_CATALOG_EMAIL }}",
                "RACKET_CATALOG_PASSWORD": "${{ secrets.RACKET_CATALOG_PASSWORD }}",
            },
        )
        install = step(reader, "Install the published version in a fresh consumer")
        self.assertEqual(publish["if"], "steps.newest.outputs.version == needs.contract.outputs.version")
        self.assertEqual(install["if"], publish["if"])
        names = [item.get("name") for item in reader["steps"]]
        self.assertLess(names.index(newest["name"]), names.index(install["name"]))
        # The consumer is a reader's Racket, pinned with the toolchain, in both
        # workflows that install from the catalog.
        for path, name in ((PUBLISH, "racket-install"), (VALIDATE, "registries")):
            with self.subTest(path):
                setups = [
                    item
                    for item in jobs(path)[name]["steps"]
                    if item.get("uses", "").startswith("Bogdanp/setup-racket@")
                ]
                self.assertEqual(len(setups), 1)
                self.assertRegex(setups[0]["uses"], r"@[0-9a-f]{40}$")
                self.assertEqual(setups[0]["with"]["version"], "${{ steps.pins.outputs.racket }}")
        pins = workflow(".github/actions/pins/action.yml")
        self.assertIn("racket", pins["outputs"])
        self.assertIn("RACKET_VERSION", pins["runs"]["steps"][0]["run"])

    def test_the_contract_job_alone_requires_the_tag_of_its_checkout(self):
        found = jobs(PUBLISH)
        named = "Require the tag's version"
        holders = [name for name, job in found.items() for item in job["steps"] if item.get("name") == named]
        self.assertEqual(holders, ["contract"])
        # github_release_test holds the rule itself; the step hands it the tag.
        self.assertEqual(run(found["contract"], named), 'python3 ci/github_release.py version "$RELEASE_TAG"')
        self.assertEqual(step(found["contract"], named)["env"]["RELEASE_TAG"], "${{ github.ref_name }}")

    def test_dispatches_at_one_tag_wait_for_each_other(self):
        self.assertEqual(
            workflow(PUBLISH)["concurrency"], {"group": "publish-${{ github.ref_name }}", "cancel-in-progress": False}
        )

    def test_release_dispatches_publication_after_the_release_is_public(self):
        release = jobs(RELEASE)["release"]
        self.assertEqual(release["permissions"]["actions"], "write")
        scripts = [item.get("run", "") for item in release["steps"]]
        publish = [index for index, script in enumerate(scripts) if "github_release.py publish-draft" in script]
        dispatch = [index for index, script in enumerate(scripts) if "gh workflow run publish.yml" in script]
        self.assertEqual(len(publish), 1)
        self.assertEqual(len(dispatch), 1)
        self.assertLess(publish[0], dispatch[0])
        script = run(release, "Publish the language packages at the tag")
        self.assertEqual(script, scripts[dispatch[0]])
        self.assertTrue(script.startswith("gh workflow run publish.yml"))
        self.assertTrue(script.endswith('--ref "refs/tags/$RELEASE_TAG"'))


if __name__ == "__main__":
    unittest.main()
