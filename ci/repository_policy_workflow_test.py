"""repository-policy.yml, which compares GitHub with the committed policy, for infrastructure-check.

tools/repository_policy_test.py holds what the command does with what it reads.
"""

import unittest

from workflows import workflow

PATH = ".github/workflows/repository-policy.yml"


class RepositoryPolicyTest(unittest.TestCase):
    def test_the_workflow_reads_weekly_and_only_reports(self):
        document = workflow(PATH)
        self.assertEqual(document["permissions"], {})
        self.assertTrue(document["on"]["schedule"])
        self.assertEqual(
            document["on"]["push"],
            {
                "branches": ["dev"],
                "paths": [".github/repository-policy.json", ".github/rulesets/**", PATH, "tools/repository-policy.py"],
            },
        )
        # The workflow token holds nothing, and the app token reads. GitHub
        # shows bypass actors and merge settings only to an administrator, so
        # this run reports those as unchecked, and a change on GitHub is the
        # maintainer's --apply.
        self.assertEqual(list(document["jobs"]), ["drift"])
        drift = document["jobs"]["drift"]
        self.assertNotIn("permissions", drift)
        token = next(step["with"] for step in drift["steps"] if step.get("id") == "app")
        granted = {name: level for name, level in token.items() if name.startswith("permission-")}
        self.assertEqual(granted, {"permission-administration": "read", "permission-security-events": "read"})
        self.assertEqual(
            [step["run"] for step in drift["steps"] if "run" in step], ["python3 tools/repository-policy.py"]
        )


if __name__ == "__main__":
    unittest.main()
