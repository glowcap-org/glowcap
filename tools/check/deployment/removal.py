"""Exercise a reviewed deployment and the separate recovery commands on a disposable host."""

import json
import select
import subprocess
from contextlib import contextmanager


def configured_removal(deploy, *, mode):
    deploy.env["COMPOSE_PROJECT_NAME"] = "unrelated"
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
    state = "removed" if mode == "--deployment-removal" else "stopped"
    target.write_text(json.dumps(dict(owner="pat", bots={"iris": {"state": state}})))
    proposed = json.loads(deploy.validate(target.read_text()).stdout)
    assert json.loads(deploy.validate(target.read_text(), external=True).stdout) == proposed
    invalid = deploy.validate('{"owner":"pat","unexpected-private-field":1}', external=True, ok=False)
    assert not invalid.stdout and "unexpected-private-field" not in invalid.stderr
    saved = configure("--register", target, "--if-current", "absent")
    assert proposed == {"generation": saved["generation"]}
    configure("--remove", "wren", ok=False)
    configure("--release", "wren", ok=False)
    deploy.call("configure", "--release", "iris", "--remove", "iris", ok=False)
    if mode != "--deployment-removal":
        # Iris is managed by project identity, Wren is explicitly selected.
        preview = configure("--adopt", "iris")
        assert preview["project"] == project
        assert configure("--adopt", "iris", "--confirm", preview["confirm"])["managed"]
        # A previous cleanup stopped after retiring Wren. Approve its remaining
        # storage in the same plan as Iris, without reopening Wren's session.
        (bots / "wren").rename(bots / ".deleting-wren")
        prior = "glowcap-member-wren-" + untouched.decode()
        case["held"] = volumes + [name.replace(project, prior) for name in volumes]
        scenario.write_text(json.dumps(case))
        target.write_text(json.dumps(dict(owner="pat", bots={"wren": {"state": "removed"}})))
        configure("--register", target, "--if-current", saved["generation"])
        live_release(deploy, configure, mode)
        return
    # Files-only init has no store to check. Local-only review remains available.
    scenario.write_text(
        json.dumps(case | {"containers": [], "held": [], "missing": ["session-state", "bot-home", "bot-state"]})
    )
    assert not configure("--remove", "iris")["removal"]["storage"]["present"]
    scenario.write_text(json.dumps(case))
    preview = configure("--remove", "iris")
    assert preview["removal"]["project"] == project, preview
    assert sorted(preview["removal"]["storage"]["present"]) == sorted(volumes), preview
    assert preview["removal"]["services"] == {"bot": "a" * 64, "session": "b" * 64}
    assert preview["removal"]["workspaces"][0]["name"] == "one"
    token = preview["confirm"]
    journal = iris / "release.json"
    journal.write_text("{}")
    configure("--remove", "iris", "--confirm", token, ok=False)
    interrupted = configure("--remove", "iris")
    assert "unconfirmed" in interrupted["summary"]
    journal.unlink()
    configure("--remove", "iris", "--confirm", interrupted["confirm"], ok=False)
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
        "down" in cmd or cmd[0] in ("stop", "rm") or cmd[:2] == ["volume", "rm"]
        for cmd in map(json.loads, deploy.log.read_text().splitlines())
    )
    token = configure("--remove", "iris")["confirm"]
    configure("--remove", "iris", "--confirm", token, ok=False)
    case = json.loads(scenario.read_text())
    calls = list(map(json.loads, deploy.log.read_text().splitlines()))
    assert not any("down" in cmd for cmd in calls)
    assert [(cmd[0], cmd[-1]) for cmd in calls if cmd[0] in ("stop", "rm")] == [
        (action, row[0]) for row in containers for action in ("stop", "rm")
    ]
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
    assert inventory["iris"] is None and inventory["wren"]["state"] == "active", inventory

    # A missing directory cannot authorize deleting a detached volume by name.
    case = json.loads(scenario.read_text())
    case["held"] = ["glowcap-member-iris-" + "c" * 32 + "_session-state"]
    scenario.write_text(json.dumps(case))
    orphan = configure("--remove", "iris", ok=False)
    assert json.loads(deploy.call("inventory", "--removed", "iris").stdout)["iris"]["state"] == "blocked"
    assert "confirm" not in orphan and json.loads(scenario.read_text())["removed"] == case["removed"]
    retained_copy(deploy)
    external_backup(deploy)


def retained_copy(deploy):
    """Retained files are reviewed independently of the current bot or Docker."""
    log = deploy.log.read_bytes()
    retained = deploy.workspace / "retained"
    project = "glowcap-member-wren-" + "d" * 32
    copy = retained / project
    edits = copy / "projects" / "desk" / "edits"
    edits.parent.mkdir(parents=True)
    edits.write_text("private changes")
    neighbor = retained / ("glowcap-member-wren-" + "e" * 32)
    neighbor.mkdir()
    live = deploy.workspace / "bots" / "wren" / "project-id"
    identity = live.read_bytes()

    def retire(*args, ok=True):
        return deploy.call("retire-copy", "--project", project, "--json", *args, ok=ok)

    for bad in ("wren", "../" + project, project + "/.."):
        deploy.call("retire-copy", "--project", bad, ok=False)
    for marker in ("reset-pending.json", "reset-rebuild.json"):
        path = deploy.workspace / "console" / marker
        path.write_text("{}")
        retire(ok=False)
        path.unlink()
    extra = copy / "unrecognized"
    extra.touch()
    retire(ok=False)
    extra.unlink()
    extra = edits.parent / "link"
    extra.symlink_to(live)
    retire(ok=False)
    extra.unlink()
    extra.hardlink_to(edits)
    retire(ok=False)
    extra.unlink()
    preview = json.loads(retire().stdout)
    assert preview["files"] == 1 and preview["bytes"] == len("private changes")
    edits.write_text("new work")
    retire("--confirm", preview["confirm"], ok=False)
    token = json.loads(retire().stdout)["confirm"]

    # Simulate a crash after the rename, before the first file was erased.
    staged = retained / (".deleting-" + project)
    copy.rename(staged)
    retire("--confirm", token, ok=False)
    copy.mkdir()
    retire(ok=False)
    copy.rmdir()
    retry = json.loads(retire().stdout)
    assert retry["staged"] and retry["confirm"] != token
    assert json.loads(retire("--confirm", retry["confirm"]).stdout)["removed"] == project
    assert not staged.exists() and not copy.exists()
    assert "confirm" not in json.loads(retire().stdout)
    assert live.read_bytes() == identity and neighbor.is_dir()
    assert deploy.log.read_bytes() == log


def external_backup(deploy):
    """Only the whole backup explicitly selected by the host can be retired."""
    log = deploy.log.read_bytes()
    folder = deploy.scratch.resolve() / "private backups"
    folder.mkdir(mode=0o700)
    backup = folder / "rooms-backup.abcXYZ12"
    backup.mkdir(mode=0o700)
    mounts = backup / "mounts"
    mounts.write_text("volume\t@base\tdirectory:/state\tdirectory-state\trooms_directory-state\n")
    config = backup / "config.tgz"
    config.write_text("config")
    neighbor = folder / "rooms-backup.abcXYZ13"
    neighbor.mkdir()

    def retire(*args, path=backup, ok=True):
        return deploy.call("retire-copy", "--backup", path, "--json", *args, ok=ok)

    retire(ok=False)
    volumes = backup / "volumes"
    volumes.mkdir(mode=0o700)
    volume = volumes / "rooms_directory-state.tgz"
    volume.write_text("data")
    for item in (mounts, config, volume):
        item.chmod(0o600)
    retire(path=backup.name, ok=False)
    retire(path=folder, ok=False)
    retire(path=deploy.workspace / backup.name, ok=False)
    retire(path=f"{folder}//{backup.name}", ok=False)
    for item in (folder, backup, volumes, volume):
        mode = item.stat().st_mode
        item.chmod(mode | 0o020)
        retire(ok=False)
        item.chmod(mode)
    retire(path=neighbor / ".." / backup.name, ok=False)
    alias = deploy.scratch / "alias"
    alias.symlink_to(folder)
    retire(path=alias / backup.name, ok=False)
    link = volumes / "link.tgz"
    link.symlink_to(mounts)
    retire(ok=False)
    link.unlink()
    extra = backup / "personal"
    extra.touch()
    retire(ok=False)
    extra.unlink()
    review = json.loads(retire().stdout)
    assert review["backup"] == str(backup) and review["files"] == 3
    config.write_text("replacement")
    retire("--confirm", review["confirm"], ok=False)
    assert config.exists() and volume.exists()
    token = json.loads(retire().stdout)["confirm"]
    assert json.loads(retire("--confirm", token).stdout)["removed"] == str(backup)
    assert neighbor.exists() and not backup.exists()
    assert deploy.log.read_bytes() == log


def live_release(deploy, configure, mode):
    """Only Docker is simulated. The session, directory, membership and grant are real."""
    binary = str(deploy.binary)
    rooms = [binary, "apps", "rooms"]
    state = deploy.scratch / "session"
    ready = deploy.scratch / "ready"
    env = dict(deploy.env, GLOWCAP_ROOMS_PRIVATE_STARTUP="1")

    @contextmanager
    def serve(*args):
        command = [*rooms, *args]
        with subprocess.Popen(command, env=env, stdout=subprocess.PIPE, text=True) as child:
            try:
                assert child.stdout is not None
                assert select.select([child.stdout], [], [], 15)[0], "Rooms startup timed out"
                line = child.stdout.readline().strip()
                assert line, "Rooms startup failed"
                yield line
            finally:
                child.terminate()
                try:
                    child.wait(5)
                except subprocess.TimeoutExpired:
                    child.kill()

    def session(*args, directory=state):
        command = [*rooms, "session", *args, f"--dir={directory}"]
        result = subprocess.run(command, env=env, check=True, timeout=15, capture_output=True)
        return json.loads(result.stdout)

    staged = deploy.scratch / "staged"

    def staged_session():
        return serve("session", "serve", f"--dir={staged}", "--transport=tcp", "--port=0")

    with staged_session():
        if mode == "--deployment-release-storage":
            session("access", "issue", "--id=retained", "--label=retained", "--rights=observer", directory=staged)
    manager = deploy.scratch / "manager"
    owner = deploy.scratch / "owner"
    with (
        serve("directory", "serve", "--transport=tcp", "--port=0") as announcement,
        serve(
            "session",
            "serve",
            f"--dir={manager}",
            "--transport=iroh",
            "--reachability=direct",
            f"--readiness-file={owner}",
            "--dial-transports=tcp",
        ),
        serve(
            "session",
            "serve",
            "--transport=iroh",
            "--reachability=direct",
            f"--dir={state}",
            f"--readiness-file={ready}",
            "--dial-transports=tcp",
        ),
    ):
        port = int(announcement.removeprefix("ROOMS-SERVER-LISTENING "))
        session("join", f"--locator=127.0.0.1:{port}", "--nick=pat", "--room=orchard", directory=manager)
        session("join", f"--locator=127.0.0.1:{port}", "--nick=iris", "--room=orchard")
        session("access", "issue", "--id=agent", "--label=bot", "--rights=collaborator")
        deploy.env.update(
            RELEASE_SESSION=str(state),
            RELEASE_STAGED=str(staged),
            RELEASE_READY=str(ready),
            RELEASE_CLI=binary,
            RELEASE_ROOT=str(deploy.workspace),
            RELEASE_LOCATOR=f"127.0.0.1:{port}",
            RELEASE_OWNER=str(owner),
        )
        override = deploy.workspace / "bots/iris/compose.override.yml"
        override.symlink_to(ready)
        configure("--remove", "iris", ok=False)
        override.unlink()
        override.write_text("{}")
        (deploy.workspace / "bots.override.yml").write_text("{}")
        scenario = deploy.scratch / "removal.json"
        case = json.loads(scenario.read_text())
        if mode == "--deployment-release-storage":
            # A local-only deletion could have staged Wren with its grants intact.
            blocked = configure(ok=False)
            assert "confirm" not in blocked and "issued access" in blocked["failure"], blocked
            with staged_session():
                session("access", "revoke", "--id=retained", directory=staged)
            scenario.write_text(
                json.dumps(case | {"containers": [], "removed": [v for v in case["held"] if "-iris-" in v]})
            )
            blocked = configure(ok=False)
            assert "confirm" not in blocked
            assert blocked["conditions"]["remove/iris"]["status"] == "failed"
            for drift in ("old_override", "old_image", "nested", "subpath", "redirect", "foreign_image", "extra_bind"):
                scenario.write_text(json.dumps(case | {drift: True}))
                refused = configure(ok=False)
                assert "confirm" not in refused, drift
                if drift != "old_image":
                    assert "image and command" in refused["failure"], (drift, refused)
                if drift in ("foreign_image", "extra_bind"):
                    assert configure("--remove", "iris")["confirm"]
                elif drift in ("old_override", "subpath"):
                    assert "confirm" not in configure("--remove", "iris", ok=False)
            return
        if mode == "--deployment-release":
            scenario.write_text(json.dumps(case))
            plan = configure()
            assert plan["conditions"]["remove/iris"]["status"] == "pending", plan
            assert "iris" not in plan["target"]["bots"] and plan["conditions"]["remove/iris"]["managed"]
            assert plan["execution"]["format"] == "rooms.execution.v1"
            destroy, staged = plan["execution"]["actions"]
            assert staged["resource"] == "remove/wren" and staged["action"] == "destroy"
            assert (
                staged["verifySession"]
                and not staged["stopAgent"]
                and not staged["rooms"]
                and len(staged["volumes"]) == 3
            )
            assert destroy["resource"] == "remove/iris" and destroy["action"] == "destroy"
            assert destroy["stopAgent"]
            text = deploy.call("configure").stdout
            assert "Bots to permanently remove" in text and "orchard" in text and "Delete working copy one" in text, (
                text
            )
            assert "--apply --confirm " + plan["confirm"] in text and "ocapn://" not in text
            assert destroy["rooms"] == ["orchard"] and destroy["workspaces"] == ["one"]
            assert [grant["id"] for grant in destroy["grants"]] == ["agent"]
            assert destroy["grants"][0]["label"] == "bot" and 'labeled "bot"' in text
            assert len(destroy["volumes"]) == 3 and "ocapn://" not in json.dumps(plan)
            checkout = override.parent / "projects/two"
            checkout.mkdir()
            configure("--apply", "--confirm", plan["confirm"], ok=False)
            checkout.rmdir()
            configure("--apply", ok=False)
            configure("--apply", "--confirm", plan["confirm"], "--node", "owner", ok=False)
            preview = configure("--release", "iris")
            assert preview["release"]["rooms"] == ["orchard"], preview
            assert [grant["id"] for grant in preview["release"]["grants"]] == ["agent"]
            assert "ocapn://" not in json.dumps(preview)
            session("access", "issue", "--id=guest", "--label=guest", "--rights=observer")
            configure("--apply", "--confirm", plan["confirm"], ok=False)
            configure("--release", "iris", "--confirm", preview["confirm"], ok=False)
            case = json.loads(scenario.read_text())
            assert not case.get("agent_stopped")
            scenario.write_text(json.dumps(case | {"restarting": True}))
            restarting = configure()
            assert restarting["execution"]["actions"][0]["stopAgent"]
            current = configure("--release", "iris")
            assert current["release"]["stopAgent"]
            assert current["release"]["rooms"] == ["orchard"]
            scenario.write_text(json.dumps(case))
            assert configure()["confirm"] not in (plan["confirm"], restarting["confirm"])
            return

        case["restarting"] = True
        scenario.write_text(json.dumps(case | {"storage": {}}))
        refreshed = configure()
        # Exercise the gap between the live inventory and session shutdown.
        scenario.write_text(json.dumps(case | {"storage": {}, "late_grant": True}))
        refused = configure("--apply", "--confirm", refreshed["confirm"], ok=False)
        assert "stopped session" in refused["failure"], refused
        after = json.loads(scenario.read_text())
        assert not after["containers"] and not after["removed"] and override.parent.exists()
        assert "confirm" not in configure(ok=False)
        # A restart to settle the late grant must not recreate the agent.
        with serve(
            "session",
            "serve",
            "--transport=iroh",
            "--reachability=direct",
            f"--dir={state}",
            f"--readiness-file={ready}",
            "--dial-transports=tcp",
        ):
            session("access", "revoke", "--id=late")
            assert all(row["state"] == "revoked" for row in session("access", "list")["accesses"])
        retry = configure()
        assert retry["confirm"] != refreshed["confirm"]
        applied = configure("--apply", "--confirm", retry["confirm"])
        assert applied["converged"] and applied["conditions"]["remove/iris"]["status"] == "current"
        assert applied["conditions"]["remove/wren"]["status"] == "current"
        assert not override.parent.exists() and not (deploy.workspace / "bots/.deleting-wren").exists()
        again = configure()
        assert "remove/iris" not in again["conditions"]
        assert again["converged"] and not again["execution"]["actions"] and "confirm" not in again
        assert json.loads(scenario.read_text())["agent_stopped"]
