"""Reset only the volumes Compose resolves for the deployment, even when an override renames them."""

import json


def selected_volumes(call, env, log):
    env["CUSTOM_VOLUMES"] = "1"
    try:
        first = json.loads(call("inventory").stdout)
        assert len(first["configuration"]) == 32
        env["PRIVATE_SETTING"] = "private-setting-value"
        try:
            changed = call("inventory").stdout
            assert env["PRIVATE_SETTING"] not in changed
            assert first["configuration"] != json.loads(changed)["configuration"]
        finally:
            del env["PRIVATE_SETTING"]
        before = len(log.read_text())
        call("reset", "all", "--yes")
        calls = [json.loads(line) for line in log.read_text()[before:].splitlines()]
        assert [a[-1] for a in calls if a[:2] == ["volume", "rm"]] == ["custom-session", "custom-directory"]
        for flag, reason in (
            ("DETACHED_VOLUME", "DetachedVolume"),
            ("OTHER_DEPLOYMENT", "ForeignDeployment"),
            ("FOREIGN_VOLUME", "ForeignVolume"),
            ("EXTERNAL_VOLUMES", "ExternalDeploymentVolume"),
            ("BIND_VOLUME", "UnsupportedDeploymentMount"),
            ("SHARED_VOLUME", "AmbiguousDeploymentVolume"),
        ):
            env[flag] = "1"
            try:
                before = len(log.read_text())
                refused = call("reset", "session", "--yes", ok=False)
                assert reason in refused.stderr, refused.stderr
                calls = [json.loads(line) for line in log.read_text()[before:].splitlines()]
                assert not any("down" in a or a[:2] == ["volume", "rm"] for a in calls)
            finally:
                del env[flag]
    finally:
        del env["CUSTOM_VOLUMES"]
