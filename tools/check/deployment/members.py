"""Exercise named member provisioning and isolation through the installed CLI."""

import json
import time
from concurrent.futures import ThreadPoolExecutor


def named_members(deploy):
    call, root = deploy.call, deploy.workspace / "bots"
    deploy.env["EXPECT_SESSION_ENV_FILE"] = "/dev/null"
    # A shell setting cannot redirect a deployment to another project's file.
    deploy.env["GLOWCAP_ROOMS_SESSION_ENV_FILE"] = "/some/other/deployment/session.env"
    call("up", "--image", "fixture:rooms")
    shared = deploy.workspace / "session.env"
    shared.write_text("GLOWCAP_ROOMS_SESSION_RELAY_ALIAS_URL=wss://rooms.example/relay\n")
    deploy.env["EXPECT_SESSION_ENV_FILE"] = str(shared)
    call("up")
    call("bots", "init", "scout", "../escape", ok=False)
    assert not root.exists()
    call("bots", "init", "scout", "scout", ok=False)
    assert not root.exists()
    before = deploy.log.read_text()
    call("bots", "init", "scout")
    assert deploy.log.read_text() == before
    # The agents' Dockerfile is copied once and is the operator's from then on.
    dockerfile = deploy.workspace / "bot-image/Dockerfile"
    assert "AGENT_PACKAGE" in dockerfile.read_text()
    dockerfile.write_text(dockerfile.read_text() + "# the operator's edit\n")
    call("bots", "init", "--room", "workshop", "scout", "editor")
    setup = [json.loads(line) for line in deploy.log.read_text().splitlines()]
    issues = [args for args in setup if "issue" in args]
    assert len(issues) == 2 and all("--allow=readFile" in args for args in issues)
    original = {}
    for nick in ("scout", "editor"):
        member = root / nick
        project = (member / "project-id").read_text()
        link = member / "bot-link"
        assert link.read_text() == "ocapn://fixture/s/fixture-bearer"
        assert link.stat().st_mode & 0o077 == 0
        assert (member / "agent-home").is_dir() and (member / "instructions/role.md").is_file()
        original[nick] = (project, link.stat().st_ino)
    assert original["scout"][0] != original["editor"][0]
    role = root / "scout/instructions/role.md"
    role.write_text("Look up sources.")
    assert (root / "editor/instructions/role.md").read_text() == ""
    before = len(deploy.log.read_text())
    call("bots", "up", "scout", "editor")
    started = [json.loads(line) for line in deploy.log.read_text()[before:].splitlines()]
    builds = [index for index, args in enumerate(started) if args[0] == "build"]
    assert len(builds) == 1, "one agents' image build per bots up"
    assert started[builds[0]] == ["build", "--tag", "glowcap-rooms-member-bot", str(dockerfile.parent)]
    assert started[builds[0] - 1][:2] == ["image", "tag"] and started[builds[0] - 1][-1] == "glowcap-rooms:selected"
    assert all(args[0] != "compose" for args in started[: builds[0]]), "a member started before its image was built"
    assert dockerfile.read_text().endswith("# the operator's edit\n")
    failing = len(deploy.log.read_text())
    refused = call("bots", "up", "scout", env={"FAIL_AGENT_BUILD": "1"}, ok=False)
    assert "bot-image/Dockerfile" in refused.stderr and "No member was started" in refused.stderr, refused.stderr
    after = [json.loads(line) for line in deploy.log.read_text()[failing:].splitlines()]
    assert after[-1][0] == "build" and all(args[0] != "compose" for args in after), after
    scout = "glowcap-member-scout-" + original["scout"][0]
    statuses = f"{scout}\tbot\tUp 2 hours (unhealthy)\nforeign\tbot\tforeign-marker"
    status_start = len(deploy.log.read_text())
    oneoff = f"{scout}\tbot\tExited (0) 1 hour ago"
    status = call("bots", "status", env={"MEMBER_ROWS": statuses, "MEMBER_ONEOFF_ROW": oneoff}).stdout
    status_calls = [json.loads(line) for line in deploy.log.read_text()[status_start:].splitlines()]
    assert len(status_calls) == 1 and status_calls[0][0] == "ps"
    assert status.index("editor") < status.index("scout")
    assert "bot: Up 2 hours (unhealthy)" in status and "Exited" not in status, status
    assert status.count("stopped") == 3 and "foreign-marker" not in status
    call("bots", "down", "editor")
    inspect_start = len(deploy.log.read_text())
    report = json.loads(call("bots", "inspect", "scout").stdout)
    assert report["status"]["unanswered"]["kind"] == "sign-in"
    stopped_env = {"MEMBER_BOT_STOPPED": "1", "MEMBER_CONTAINER": "a" * 64}
    stopped = call("bots", "inspect", "editor", env=stopped_env, ok=False)
    assert 'service "bot" is not running' in stopped.stderr
    assert f"docker cp {'a' * 64}:/bot-state/bot.log -" in stopped.stderr
    inspected = [json.loads(line) for line in deploy.log.read_text()[inspect_start:].splitlines()]
    assert len(inspected) == 3
    for nick, operands in zip(("scout", "editor"), inspected[:2], strict=True):
        assert operands[operands.index("--project-name") + 1] == f"glowcap-member-{nick}-{original[nick][0]}"
        assert operands[operands.index("exec") :] == [
            "exec",
            "-T",
            "bot",
            "/runtime/bin/glowcap",
            "apps",
            "rooms",
            "bot",
            "status",
            "--dir=/bot-state",
        ]
    lookup = inspected[-1]
    assert lookup[:4] == ["ps", "--all", "--quiet", "--no-trunc"]
    assert f"label=com.docker.compose.project=glowcap-member-editor-{original['editor'][0]}" in lookup
    assert "label=com.docker.compose.service=bot" in lookup and "label=com.docker.compose.oneoff=False" in lookup
    for container in ("", "x" * 64, "a" * 64 + "\n" + "b" * 64):
        logs = call("bots", "logs", "editor", env={"MEMBER_CONTAINER": container})
        assert "backup-plan" in logs.stderr and "docker cp" not in logs.stderr
    calls = [json.loads(line) for line in deploy.log.read_text()[before:].splitlines()]
    assert all("issue" not in args and "--volumes" not in args for args in calls)
    assert [args[args.index("--project-name") + 1] for args in calls if "down" in args] == [
        "glowcap-member-editor-" + original["editor"][0]
    ]
    assert role.read_text() == "Look up sources."
    assert all((root / nick / "bot-link").stat().st_ino == seen[1] for nick, seen in original.items())
    broken = call("bots", "up", "--room", "workshop", "juniper", env={"FAIL_MEMBER_ISSUE": "1"}, ok=False)
    assert "fixture-bearer" not in broken.stdout + broken.stderr
    assert not (root / "juniper/bot-link").exists()
    before = len(deploy.log.read_text())
    call("bots", "up", "direct-only")
    calls = [json.loads(line) for line in deploy.log.read_text()[before:].splitlines()]
    register = next(args for args in calls if "--exact-nick" in args)
    assert "join" in register and "--home-locator=http://directory:8080/locator" in register
    assert all("status" not in args and "start" not in args for args in calls)
    assert all(not arg.startswith("--room") for arg in register)
    before = len(deploy.log.read_text())
    call("bots", "up", "--room", "garden", "scout")
    calls = [json.loads(line) for line in deploy.log.read_text()[before:].splitlines()]
    register = next(args for args in calls if "--exact-nick" in args)
    assert "join" in register and "--room=garden" in register
    assert all(not arg.startswith(("--locator", "--home-locator")) for arg in register)
    before = len(deploy.log.read_text())
    call("bots", "init", "--room", "garden", "recovered")
    calls = [json.loads(line) for line in deploy.log.read_text()[before:].splitlines()]
    register = next(args for args in calls if "--exact-nick" in args)
    assert (
        "join" in register
        and "--room=garden" in register
        and "--home-locator=http://directory:8080/locator" in register
    )
    assert all("status" not in args and "start" not in args for args in calls)
    before = len(deploy.log.read_text())
    call("bots", "init", "--locator", "http://custom/locator", "custom")
    calls = [json.loads(line) for line in deploy.log.read_text()[before:].splitlines()]
    register = next(args for args in calls if "--exact-nick" in args)
    assert "join" in register and "--locator=http://custom/locator" in register
    assert all(not arg.startswith("--home-locator") for arg in register)
    call("bots", "session", "scout", "--", "access", "list")
    multiple_rooms(deploy)
    independent_member_changes(deploy)
    admin_inbox(deploy)
    for name, args in (("editor", ("up", "editor")), ("bot-admin", ("admin",))):
        identity = root / name / "project-id"
        identity.unlink()
        before = deploy.log.read_text()
        recovery = call("bots", *args, ok=False)
        assert "restore" in recovery.stderr and "project-id" in recovery.stderr
        assert deploy.log.read_text() == before and not identity.exists()


def independent_member_changes(deploy):
    """A suspended rollout excludes that member and the base, while another member can stop."""
    marker = deploy.scratch / "member-waiting"
    with ThreadPoolExecutor(max_workers=1) as executor:
        started = executor.submit(deploy.call, "bots", "up", "scout", env={"MEMBER_WAIT": str(marker)})
        try:
            deadline = time.monotonic() + 5
            while not marker.exists():
                assert time.monotonic() < deadline and not started.done(), "rollout did not reach Docker"
                time.sleep(0.01)
            deploy.call("bots", "down", "editor")
            assert "Busy" in deploy.call("bots", "down", "scout", ok=False).stderr
            assert "Busy" in deploy.call("down", ok=False).stderr
        finally:
            marker.unlink(missing_ok=True)
        started.result()


def multiple_rooms(deploy):
    rooms = ["one", "two", "three", "four", "five"]
    room_options = [arg for room in rooms for arg in ("--room", room)]
    args = ("bots", "init", "--locator", "http://custom/locator", *room_options, "planner")
    before = len(deploy.log.read_text())
    failed = deploy.call(*args, env={"SLOW_MEMBER_JOIN": "1", "REFUSED_ROOM": "--room=four"}, ok=False)
    assert "confirmed room 3 of 5" in failed.stdout and "confirmed room 4" not in failed.stdout
    assert "no-such-room" in failed.stderr and "issue" not in deploy.log.read_text()[before:]
    assert not (deploy.workspace / "bots/planner/bot-link").exists()

    before = len(deploy.log.read_text())
    finished = deploy.call(*args, env={"SLOW_MEMBER_JOIN": "1"})
    calls = [json.loads(line) for line in deploy.log.read_text()[before:].splitlines()]
    joins = [parts for parts in calls if "join" in parts]
    assert [[arg for arg in parts if arg.startswith("--room=")] for parts in joins] == [
        [f"--room={room}"] for room in rooms
    ]
    assert all("--locator=http://custom/locator" in parts and "--exact-nick" in parts for parts in joins)
    assert "confirmed room 5 of 5" in finished.stdout and "issue" in calls[-1]
    assert (deploy.workspace / "bots/planner/bot-link").is_file()


def admin_inbox(deploy):
    """Drive the foreground operator through the same CLI that runs a real deployment."""
    opening = "1ff942b2-8291-4baa-973b-528b9e546cdc"

    def route(dm, peer, token, received):
        return dict(
            kind="direct",
            id=dm,
            peer=peer,
            directory="home",
            closed=False,
            introduction={"opening": token},
            openings=[token] if received else [],
        )

    def status(nick, *rows):
        home = dict(id="home", home=True, assignedNick=nick)
        return dict(ok=True, workspace=dict(directories=[home], conversations=rows))

    def line(number, text, target="remote", kind="direct"):
        notice = dict(kind="line", author="peer", marker=dict(id=number, change="said"), text=text)
        event = dict(target=dict(kind=kind, id=target), notice=notice)
        return dict(id=number, event=event, files=[])

    # A room and a second peer using the same nickname both ask for a bot.
    # Only the DM reached through the deployment session can grant that request.
    scenario = deploy.scratch / "admin.json"
    case = {
        "owner": status("owner", route("local", "bot-admin", opening, False)),
        "admin": status(
            "bot-admin",
            route("remote", "owner", opening, True),
            route("impostor", "owner", "26d49131-8668-48ed-b0af-eaff14104cdd", True),
        ),
        "fail_first_join": True,
        "dismissed": [14],
        "busy_before": [7],
        "inbox": [
            line(1, "create public", kind="room"),
            line(2, "create stranger", target="impostor"),
            line(3, "stop scout"),
            line(4, "create iris as Review the implementation."),
            line(5, "start iris"),
            line(6, "stop iris"),
            line(7, "list"),
            line(8, "stop iris"),
            line(9, "start iris"),
            line(10, "remove iris"),
            line(11, "confirm"),
            line(12, "list"),
            line(13, "restore iris"),
            line(14, "stop iris"),  # The host dismisses it between tick and acknowledgment.
            line(15, "stop bot-admin"),
            line(16, "confirm"),
        ],
    }
    scenario.write_text(json.dumps(case))
    template = "GLOWCAP_ROOMS_BOT_HARNESS=pi\n"
    (deploy.workspace / "bot-admin.env").write_text(template)
    before = len(deploy.log.read_text())
    output = deploy.call("bots", "admin", "--room", "workshop", env={"ADMIN_SCENARIO": str(scenario)})
    assert not json.loads(scenario.read_text())["inbox"]
    root = deploy.workspace / "bots"
    assert not (root / "public").exists() and not (root / "stranger").exists()
    assert (root / "iris/bot.env").read_text() == template
    assert (root / "iris/instructions/role.md").read_text() == "Review the implementation."
    assert (root / "iris/admin-access").read_text().strip() == "managed"
    assert not (root / "bot-admin/bot-link").exists()
    assert not (root / "bot-admin/confirmation").exists()
    calls = [json.loads(line) for line in deploy.log.read_text()[before:].splitlines()]
    replies = [arg[7:] for args in calls if "reply" in args for arg in args if arg.startswith("--text=")]
    assert "outside my management" in replies[0], replies
    assert "This bot is busy" in "".join(replies), replies
    assert "iris · idle" in "".join(replies) and "iris · archived" in "".join(replies), replies
    assert "cannot bring myself back" in replies[-2] and "Stopping" in replies[-1], replies
    codes = [reply.split("Send confirm ")[1].split()[0] for reply in replies if "Send confirm " in reply]
    assert len(codes) == 2 and all(code not in output.stdout + output.stderr for code in codes)
    # Each mutation follows the durable dismissal. Removal and self-stop
    # require the confirmation message, never just the original request.
    lifecycle = []
    current = None
    for args in calls:
        if "dismiss" in args:
            current = next(arg for arg in args if arg.startswith("--id="))
        if "down" in args or ("up" in args and args[-1] == "bot"):
            lifecycle.append((current, args[args.index("--project-directory") + 1], "down" in args))
    iris = str(root / "iris")
    # A retry after a partial registration must still join the requested room.
    joins = [args for args in calls if "join" in args and iris in args]
    assert ["--room=workshop" in args for args in joins] == [True, True, False, False], joins
    assert lifecycle == [
        ("--id=5", iris, False),
        ("--id=8", iris, True),
        ("--id=9", iris, False),
        ("--id=11", iris, True),
        ("--id=13", iris, False),
        ("--id=16", str(root / "bot-admin"), True),
    ], lifecycle
