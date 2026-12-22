"""The installed controller previews and confirms a single host removal under its writer lease."""

import json


def configured_removal(deploy):
    deploy.call("up", "--image", "fixture:rooms")
    deploy.call("bots", "init", "iris", "wren")
    bots = deploy.workspace / "bots"
    iris = bots / "iris"
    staged = bots / ".deleting-iris"
    neighbor = bots / "wren/project-id"
    untouched = neighbor.read_bytes()
    project = "glowcap-member-iris-" + (iris / "project-id").read_text()
    volumes = [f"{project}_{slot}" for slot in ("bot-state", "bot-home", "session-state")]
    scenario = deploy.scratch / "removal.json"
    containers = [["a" * 64, project, str(iris), "bot"], ["b" * 64, project, str(iris), "member-session"]]
    case = dict(
        current=1, held=volumes, storage={"1": "partial"}, running={"iris": True}, busy=[], containers=containers
    )
    scenario.write_text(json.dumps(case))
    (iris / "workspace.compose.yml").write_text("{}")
    (iris / "projects" / "one").mkdir(parents=True)
    (iris / "projects" / "one" / "notes").write_text("private edits")
    deploy.env["ADMIN_SCENARIO"] = str(scenario)

    def configure(*args, ok=True):
        reply = deploy.call("configure", "--json", *args, ok=ok)
        report = json.loads(reply.stdout)
        assert report["ok"] is ok, report
        return report

    target = deploy.scratch / "target.json"
    target.write_text(json.dumps(dict(owner="pat", bots={"iris": {"state": "removed"}})))
    saved = configure("--register", target, "--if-current", "absent")
    configure("--remove", "wren", ok=False)
    preview = configure("--remove", "iris")
    assert preview["removal"]["project"] == project, preview
    assert sorted(preview["removal"]["storage"]["present"]) == sorted(volumes), preview
    assert preview["removal"]["services"] == {"bot": "a" * 64, "session": "b" * 64}
    assert preview["removal"]["workspaces"][0]["name"] == "one"
    token = preview["confirm"]
    deploy.call("retire", "iris", "--generation", saved["generation"], "--confirm", token, ok=False)

    # A replacement agent, a copied project, a busy agent and another checkout must all block deletion.
    for changes in (
        {"containers": [["c" * 64, *containers[0][1:]], containers[1]]},
        {"containers": [["a" * 64, project, str(bots / "wren"), "bot"]]},
        {"busy": [1]},
    ):
        scenario.write_text(json.dumps(case | changes))
        configure("--remove", "iris", "--confirm", token, ok=False)
    scenario.write_text(json.dumps(case))
    home = iris / "agent-home"
    home.rename(deploy.scratch / "previous sign-in")
    home.mkdir()
    configure("--remove", "iris", "--confirm", token, ok=False)
    token = configure("--remove", "iris")["confirm"]
    (iris / "projects" / "two").mkdir()
    configure("--remove", "iris", "--confirm", token, ok=False)
    assert (iris / "projects" / "one" / "notes").read_text() == "private edits"
    token = configure("--remove", "iris")["confirm"]

    # Recreating a volume under the same name invalidates the preview before even stopping the bot.
    case = json.loads(scenario.read_text())
    case["created"] = {volumes[0]: "2026-01-02T00:00:00Z"}
    scenario.write_text(json.dumps(case))
    configure("--remove", "iris", "--confirm", token, ok=False)
    assert not any(
        "down" in cmd or cmd[:2] == ["volume", "rm"] for cmd in map(json.loads, deploy.log.read_text().splitlines())
    )
    token = configure("--remove", "iris")["confirm"]
    configure("--remove", "iris", "--confirm", token, ok=False)
    case = json.loads(scenario.read_text())
    assert len(case["removed"]) == 1 and staged.is_dir() and not iris.exists(), case

    # The retired name cannot be reused. The next approval covers only what remains.
    deploy.call("bots", "init", "iris", ok=False)
    case["storage"] = {}
    scenario.write_text(json.dumps(case))
    configure("--remove", "iris", "--confirm", token, ok=False)
    retry = configure("--remove", "iris")
    assert retry["removal"]["retired"] and retry["confirm"] != token, retry
    assert configure("--remove", "iris", "--confirm", retry["confirm"])["removed"] == "iris"
    assert not staged.exists() and not iris.exists()
    assert sorted(json.loads(scenario.read_text())["removed"]) == sorted(volumes)
    assert neighbor.read_bytes() == untouched
    assert configure("--remove", "iris")["removed"] == "iris"
    inventory = json.loads(deploy.call("inventory", "--removed", "iris", "--removed", "wren").stdout)
    assert inventory["iris"] is None and inventory["wren"]["active"], inventory

    # A missing directory cannot authorize deleting a detached volume by name.
    case = json.loads(scenario.read_text())
    case["held"] = ["glowcap-member-iris-" + "c" * 32 + "_session-state"]
    scenario.write_text(json.dumps(case))
    orphan = configure("--remove", "iris", ok=False)
    assert json.loads(deploy.call("inventory", "--removed", "iris").stdout)["iris"]["reason"]
    assert "confirm" not in orphan and json.loads(scenario.read_text())["removed"] == case["removed"]
