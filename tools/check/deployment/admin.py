"""Exercise the installed operator inbox with a recording Docker client."""

import json
import sys
from pathlib import Path

from .members import missing_project

TEMPLATE = "GLOWCAP_ROOMS_BOT_HARNESS=pi\n"


def line(number, text, target="remote", kind="direct"):
    notice = dict(kind="line", author="peer", marker=dict(id=number, change="said"), text=text)
    event = dict(target=dict(kind=kind, id=target), notice=notice)
    return dict(id=number, event=event, files=[])


def admin_case(deploy):
    """Both host proofs share the same enrolled owner and untrusted peer."""
    deploy.call("up", "--image", "fixture:rooms")
    deploy.call("bots", "init", "scout")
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

    (deploy.workspace / "bot-admin.env").write_text(TEMPLATE)
    return {
        "owner": status("owner", route("local", "bot-admin", opening, False)),
        "admin": status(
            "bot-admin",
            route("remote", "owner", opening, True),
            route("impostor", "owner", "26d49131-8668-48ed-b0af-eaff14104cdd", True),
        ),
        "dismissed": [],
        "busy": [],
    }


def admin_inbox(deploy):
    """Only the DM reached through the deployment session can grant an action."""
    case = admin_case(deploy)
    case.update(
        fail_first_join=True,
        dismissed=[15],
        busy=[6],
        inbox=[
            line(1, "create public", kind="room"),
            line(2, "create stranger", target="impostor"),
            line(3, "stop scout"),
            line(4, "create iris as Review the implementation."),
            line(5, "start iris"),
            line(6, "stop iris"),
            line(7, "list"),
            line(8, "stop iris"),
            line(9, "start iris"),
            line(10, "tear it down"),
            line(11, "Yes, go ahead."),
            line(12, "list"),
            line(13, "tear it down"),
            line(14, "restore iris"),
            line(15, "stop iris"),  # The host dismisses it between tick and acknowledgment.
            line(16, "stop bot-admin"),
            line(17, "confirm"),
        ],
    )
    replies, lifecycle, calls = run_admin(deploy, case)
    root = deploy.workspace / "bots"
    assert not (root / "public").exists() and not (root / "stranger").exists()
    assert (root / "iris/bot.env").read_text() == TEMPLATE
    assert (root / "iris/instructions/role.md").read_text() == "Review the implementation."
    assert (root / "iris/admin-access").read_text().strip() == "managed"
    assert not (root / "bot-admin/bot-link").exists()
    assert not (root / "bot-admin/confirmation").exists()
    assert not replies[1] and not replies[2] and not replies[15]
    assert "outside my management" in replies[3], replies
    assert "This bot is busy" in replies[6], replies
    # A retry after a failed join keeps the new target until archival.
    assert "remove iris" in replies[10] and "Archived iris" in replies[11], replies
    assert "iris · idle" in replies[7] and "iris · archived" in replies[12], replies
    assert "Which bot" in replies[13], replies
    assert "cannot bring myself back" in replies[16] and "Stopping" in replies[17], replies
    iris = str(root / "iris")
    # A retry after a partial registration must still join the requested room.
    joins = [args for args in calls if "join" in args and iris in args]
    assert ["--room=workshop" in args for args in joins] == [True, True, False, False], joins
    assert lifecycle == [
        (5, "iris", "up"),
        (8, "iris", "down"),
        (9, "iris", "up"),
        (11, "iris", "down"),
        (14, "iris", "up"),
        (17, "bot-admin", "down"),
    ], lifecycle
    # An enrolled member with a damaged project identity cannot be
    # operated, but it must not block the planner or hide healthy peers.
    (root / "scout/admin-access").write_text("managed")
    (root / "scout/project-id").write_text("broken")
    admin_plans(deploy, case)
    admin_recovery(deploy, case)
    missing_project(deploy, "bot-admin", "admin")


def run_admin(deploy, case, planner=None):
    """Attribute each private response and lifecycle change to the dismissed request."""
    scenario = deploy.scratch / "admin.json"
    scenario.write_text(json.dumps(case))
    env = {"ADMIN_SCENARIO": str(scenario)}
    if planner:
        env["GLOWCAP_ROOMS_ADMIN_PLANNER"] = str(planner)
    before = len(deploy.log.read_text())
    output = deploy.call("bots", "admin", "--room", "workshop", env=env)
    final = json.loads(scenario.read_text())
    assert not final["inbox"]
    calls = [json.loads(line) for line in deploy.log.read_text()[before:].splitlines()]
    replies = {row["id"]: "" for row in case["inbox"]}
    lifecycle = []
    codes = set()
    current = None
    for args in calls:
        if "dismiss" in args:
            current = next(int(arg[5:]) for arg in args if arg.startswith("--id="))
        if "reply" in args:
            text = next(arg[7:] for arg in args if arg.startswith("--text="))
            if "Send confirm " in text:
                code = text.split("Send confirm ")[1].split()[0]
                assert code not in output.stdout + output.stderr
                assert code not in codes
                codes.add(code)
            replies[current] += text + "\n"
        if "down" in args or (args[-1] == "bot" and ("up" in args or "stop" in args)):
            project = args[args.index("--project-directory") + 1]
            member = Path(project).relative_to(deploy.workspace / "bots")
            verb = next(arg for arg in args if arg in ("up", "down", "stop"))
            lifecycle.append((current, str(member), verb))
    case["running"] = final["running"]
    case["removed"] = final.get("removed", [])
    return replies, lifecycle, calls


def admin_plans(deploy, case):
    """A planner proposes a single action. Only a later owner reply may authorize it."""
    root = deploy.workspace / "bots"
    (root / "iris/instructions/role.md").write_text("Private host note")
    planner = deploy.scratch / "proposal fixture"
    # Escaping this valid message leaves room for only part of the context.
    follow_up = "What if I change my mind? " + '"' * 1930
    responses = {
        "Can you make me a writer?": "PLAN create quill as Draft notes.",
        "Actually, just summarize.": "PLAN create quill as Summarize notes.",
        "Try two changes.": "PLAN create stray as Take notes.\nPLAN stop iris",
        "What can you do?": "CHECK iris",
        "I need someone to check the docs.": "PLAN create wren as Review the docs.",
        "Yes, go ahead. I don't need the files.": "PLAN remove wren",
        follow_up: "SAY You can restore wren later.",
    }
    planner.write_text(
        f"#!{sys.executable}\n"
        "import json, pathlib, sys\n"
        "request = json.load(sys.stdin)\n"
        "with pathlib.Path(__file__).with_suffix('.jsonl').open('a') as log:\n"
        "    print(json.dumps(request), file=log)\n"
        "if request['observation'] is not None:\n"
        "    assert 'iris' in request['observation'] and '#workshop' in request['observation']\n"
        "    print('SAY I can help with assignments.')\n"
        "    sys.exit(0)\n"
        f"print({responses!r}[request['message']])\n"
    )
    planner.chmod(0o700)
    case.update(
        queued=[25],
        unready=[31],
        before_approval={26: ("wren", None), 29: ("wren", "Review the docs."), 31: ("wren", "Explain the findings.")},
        inbox=[
            line(17, "Can you make me a writer?"),
            line(18, "Actually, just summarize."),
            line(19, "cancel"),
            line(20, "yes"),
            line(21, "Try two changes."),
            line(22, "yes"),
            line(23, "What can you do?"),
            line(24, "I need someone to check the docs."),
            line(25, "yes"),  # Already waiting in the inbox when bot-admin asks.
            line(26, "ok do it"),
            line(27, "status wren"),
            line(28, "role wren as Explain the findings."),
            line(29, "yes"),
            line(30, "give wren Include next steps."),
            line(31, "yes"),
            line(32, "status wren"),
            line(33, "Can you make me a writer?", kind="room"),
            line(34, "Can you make me a writer?", target="impostor"),
            line(35, "status iris"),
            line(36, "history"),
            line(37, "tear it down"),
            line(38, "Yes, go ahead. I don't need the files."),
            line(39, follow_up),
            line(40, "cancel"),
            line(41, "stop bot-admin"),
            line(42, "confirm"),
        ],
    )
    replies, lifecycle, calls = run_admin(deploy, case, planner)
    requests = [json.loads(row) for row in planner.with_suffix(".jsonl").read_text().splitlines()]
    assert [request["message"] for request in requests if request["observation"] is None] == list(responses)
    assert len(requests) == len(responses) + 1
    assert requests[0]["previous"] is None and "iris" in requests[0]["bots"]
    assert "scout · unavailable" in requests[0]["bots"]
    assert requests[1]["previous"] == {"action": "create", "name": "quill", "role": "Draft notes."}
    assert requests[2]["previous"] is None
    tools = requests[3]["tools"]
    assert tools == {"create": True, "check": True, "active": ["iris"], "archived": [], "delete": ["iris"]}, tools
    assert requests[4]["tools"] == {**tools, "check": False}
    assert requests[-2]["tools"]["active"] == ["iris", "wren"]
    assert requests[-1]["tools"] is None
    assert "Private host note" not in json.dumps([requests, replies])
    assert "Summarize notes." in replies[18] and "Cancelled" in replies[19], replies
    assert "Nothing changed" in replies[21] and "I can help with assignments." in replies[23], replies
    assert all("No matching confirmation" in replies[i] for i in (20, 22, 25)), replies
    assert "Review the docs." in replies[24] and "Should I go ahead?" in replies[24], replies
    assert "wren is ready. Open /msg wren" in replies[26], replies
    assert all(word in replies[27] for word in ("Review the docs.", "#workshop", "· ready")), replies
    assert "private-peer" not in replies[27] and "departed" not in replies[27]
    assert "Explain the findings." in replies[28] and "Include next steps." in replies[30], replies
    assert "couldn't confirm that wren is ready" in replies[31], replies
    assert all(word in replies[32] for word in ("Explain the findings.", "Include next steps.", "· ready")), replies
    assert not replies[33] and not replies[34] and "iris" in replies[35]
    assert all(word in replies[36] for word in ("create wren", "role wren", "give wren")), replies
    assert "Review the docs." not in replies[36] and "Include next steps." not in replies[36]
    assert "give wren" in requests[-2]["recent"] and "Include next steps" not in requests[-2]["recent"]
    assert requests[-1]["recent"] == ""
    for request in requests[-2:]:
        assert request["previous"] == {"action": "remove", "name": "wren", "role": ""}
    assert "remove wren" in replies[37] and "permanently" in replies[38]
    assert "restore wren later" in replies[39] and "archive wren" in replies[39]
    assert "Cancelled" in replies[40]
    assert not (root / "quill").exists() and not (root / "stray").exists()
    assert (root / "wren/instructions/role.md").read_text() == "Explain the findings.\n\nInclude next steps."
    assert (root / "wren/admin-access").read_text().strip() == "managed"
    assert any("join" in args and "--nick=wren" in args and "--room=workshop" in args for args in calls)
    assert lifecycle == [
        (26, "wren", "up"),
        (29, "wren", "stop"),
        (29, "wren", "up"),
        (31, "wren", "stop"),
        (31, "wren", "up"),
        (42, "bot-admin", "down"),
    ], lifecycle


def admin_recovery(deploy, case):
    case.update(
        started_without_receipt=[43],
        fail_first_join=False,
        revoke=[46, 48],
        inbox=[
            line(41, "remove iris"),
            line(42, "confirm"),
            line(43, "restore iris"),
            line(44, "status iris"),
            line(45, "stop iris"),
            line(46, "create finch as Index changes."),
            line(47, "remove wren"),
            line(48, "confirm"),
            line(49, "list"),
            line(50, "start scout"),
            line(51, "stop bot-admin"),
            line(52, "confirm"),
        ],
    )
    replies, lifecycle, _ = run_admin(deploy, case)
    assert (43, "iris", "up") in lifecycle
    assert "couldn't confirm" in replies[43] and "· ready" in replies[44], replies
    assert (45, "iris", "down") in lifecycle
    assert "scout · unavailable" in replies[49] and "iris · stopped" in replies[49], replies
    assert "could not verify" in replies[50] and all(bot != "scout" for _, bot, _ in lifecycle), replies
    for name in ("finch", "wren"):
        assert not (deploy.workspace / "bots" / name / "admin-access").exists()
        assert name not in replies[49]


def admin_deletion(deploy):
    """Only a fresh exact code can retire the approved private project and its three volumes."""
    root = deploy.workspace / "bots"
    case = admin_case(deploy)
    case["inbox"] = [line(1, "create iris"), line(2, "stop bot-admin"), line(3, "confirm")]
    run_admin(deploy, case)
    iris = root / "iris"
    (iris / "agent-home" / "link").symlink_to(root / "scout", target_is_directory=True)
    (root / "scout/admin-access").write_text("managed")
    # Even an explicit grant cannot authorize an operator's own data.
    protected = ("custom", "extra", "linked")
    deploy.call("bots", "init", *protected)
    for name in protected:
        member = root / name
        (member / "admin-access").write_text("managed")
        (member / "admin-delete").write_bytes((member / "project-id").read_bytes())
    (root / "custom/bot.env").write_text("GLOWCAP_ROOMS_BOT_WORKDIR=/project\n")
    (root / "extra/notes").write_text("operator data")
    (root / "linked/agent-home").rmdir()
    (root / "linked/agent-home").symlink_to(root / "scout", target_is_directory=True)
    # The CLI fixture rebinds the name before approval, then offers
    # different untrusted storage configurations.
    planner = deploy.scratch / "delete fixture"
    planner.write_text(
        f"#!{sys.executable}\n"
        "import json, sys\n"
        "request = json.load(sys.stdin)\n"
        "offer = request['tools']\n"
        "assert offer['delete'] == ['iris'] and 'scout' in offer['active']\n"
        "print('PLAN delete ' + ('scout' if 'scout' in request['message'] else 'iris'))\n"
    )
    planner.chmod(0o700)
    case.update(
        rebind={59: "iris"},
        storage={61: "external", 63: "wrong-label", 65: "shared", 67: "bind"},
        inbox=[
            *[line(i, f"delete {name}") for i, name in enumerate(protected, 48)],
            line(51, "delete iris"),
            line(52, "confirm with a note"),
            line(53, "delete bot-admin"),
            line(54, "delete scout"),
            line(55, "Permanently delete iris."),
            line(56, "yes"),
            line(57, "confirm"),  # The affirmative spent the code.
            line(58, "delete iris"),
            line(59, "confirm"),
            line(60, "delete iris"),
            line(61, "confirm"),
            line(62, "delete iris"),
            line(63, "confirm"),
            line(64, "delete iris"),
            line(65, "confirm"),
            line(66, "delete iris"),
            line(67, "confirm"),
            line(68, "remove iris"),
            line(69, "confirm"),
            line(70, "Permanently delete iris."),
            line(71, "confirm"),
            line(72, "restore iris"),
            line(73, "stop bot-admin"),
            line(74, "confirm"),
        ],
    )
    replies, lifecycle, calls = run_admin(deploy, case, planner)
    assert all("host grant" in replies[i] for i in range(48, 51)), replies
    assert "No matching" in replies[52] and all("Send confirm" not in replies[i] for i in (53, 54)), replies
    assert "permanently" in replies[55] and "exact confirmation code" in replies[56], replies
    assert "No matching" in replies[57] and "enrollment changed" in replies[59], replies
    causes = {
        61: "private volumes named for its project",
        63: "other labels",
        65: "still uses",
        67: "private volumes named",
    }
    assert all(causes[i] in replies[i] and "Nothing changed" in replies[i] for i in case["storage"]), replies
    assert "Archived iris" in replies[69] and "Permanently deleted iris" in replies[71], replies
    assert "Unknown bot" in replies[72] and not iris.exists()
    assert (root / "scout/project-id").exists()
    assert lifecycle == [(69, "iris", "down"), (71, "iris", "down"), (74, "bot-admin", "down")], lifecycle
    project = "glowcap-member-iris-" + "b" * 32
    removed = [a for a in calls if a[:2] == ["volume", "rm"]]
    assert removed == [["volume", "rm", f"{project}_{key}"] for key in ("bot-state", "bot-home", "session-state")]
    refused_removal(deploy, case)


def enroll_iris(deploy, case, first):
    """Create iris through the inbox and return its Compose project."""
    case.update(
        storage={},
        missing=[],
        inbox=[line(first, "create iris"), line(first + 1, "stop bot-admin"), line(first + 2, "confirm")],
    )
    run_admin(deploy, case)
    return "glowcap-member-iris-" + (deploy.workspace / "bots/iris/project-id").read_text()


def removals(calls):
    return [a[2] for a in calls if a[:2] == ["volume", "rm"]]


def refused_removal(deploy, case):
    """A refusal that removed nothing restores the name. The owner reads why, and the retry finishes."""
    root = deploy.workspace / "bots"
    planner = deploy.scratch / "delete fixture"
    case.update(
        storage={78: "attached", 80: "lost"},
        inbox=[
            line(75, "create iris"),
            line(76, "Permanently delete scout."),
            line(77, "delete iris"),
            line(78, "confirm"),
            line(79, "delete iris"),
            line(80, "confirm"),
            line(81, "status iris"),
            line(82, "delete iris"),
            line(83, "confirm"),
            line(84, "stop bot-admin"),
            line(85, "confirm"),
        ],
    )
    replies, _, calls = run_admin(deploy, case, planner)
    # The planner's proposal reaches the owner's own refusal, never a planning failure.
    assert "host grant" in replies[76] and "couldn't make a plan" not in replies[76], replies
    assert "still uses" in replies[78] and "left the data in place" in replies[78], replies
    assert "nothing was deleted" in replies[80] and "back under its name" in replies[80], replies
    assert "iris · stopped" in replies[81], replies
    assert "Permanently deleted iris" in replies[83], replies
    names = removals(calls)
    assert len(names) == 4 and names[0] == names[1], names
    assert not (root / "iris").exists() and not (root / ".deleting-iris").exists()
    one_volume(deploy, case)


def one_volume(deploy, case):
    """Creation can fail before Compose makes every volume. Only the volumes that exist are verified and removed."""
    root = deploy.workspace / "bots"
    project = enroll_iris(deploy, case, 86)
    # A grant written with echo ends in a newline.
    (root / "iris/admin-delete").write_text((root / "iris/project-id").read_text() + "\n")
    case.update(
        missing=["bot-home", "session-state"],
        inbox=[line(89, "delete iris"), line(90, "confirm"), line(91, "stop bot-admin"), line(92, "confirm")],
    )
    replies, _, calls = run_admin(deploy, case)
    assert "Permanently deleted iris" in replies[90], replies
    assert removals(calls) == [project + "_bot-state"], calls
    assert not (root / "iris").exists() and not (root / ".deleting-iris").exists()
    no_volumes(deploy, case)


def no_volumes(deploy, case):
    root = deploy.workspace / "bots"
    enroll_iris(deploy, case, 93)
    case.update(
        missing=["bot-state", "bot-home", "session-state"],
        inbox=[line(96, "delete iris"), line(97, "confirm"), line(98, "stop bot-admin"), line(99, "confirm")],
    )
    replies, _, calls = run_admin(deploy, case)
    assert "Permanently deleted iris" in replies[97], replies
    assert not removals(calls) and not (root / "iris").exists() and not (root / ".deleting-iris").exists()
    interrupted_deletion(deploy, case)


def interrupted_deletion(deploy, case):
    """A deletion that stopped after retiring the directory shows in list and status, reserves the name, and finishes by delete."""
    root = deploy.workspace / "bots"
    project = enroll_iris(deploy, case, 100)
    # The process died after the rename and after removing one volume.
    (root / "iris").rename(root / ".deleting-iris")
    case.update(
        removed=[project + "_bot-state"],
        inbox=[
            line(103, "list"),
            line(104, "status iris"),
            line(105, "create iris"),
            line(106, "delete iris"),
            line(107, "confirm"),
            line(108, "list"),
            line(109, "stop bot-admin"),
            line(110, "confirm"),
        ],
    )
    assert "delete iris" in deploy.call("bots", "init", "iris", ok=False).stderr
    replies, lifecycle, calls = run_admin(deploy, case)
    assert "iris · deletion incomplete. Send delete iris to finish it." in replies[103], replies
    assert "did not finish" in replies[104] and "did not finish" in replies[105], replies
    assert not (root / "iris").exists()
    assert "Permanently deleted iris" in replies[107], replies
    assert removals(calls) == [project + "_bot-home", project + "_session-state"], calls
    assert "iris" not in replies[108] and not (root / ".deleting-iris").exists(), replies
    assert lifecycle == [(110, "bot-admin", "down")], lifecycle
    partial_removal(deploy, case)


def partial_removal(deploy, case):
    """A refusal after some volumes went reports what remains, and a later delete finishes."""
    root = deploy.workspace / "bots"
    project = enroll_iris(deploy, case, 111)
    case.update(
        storage={115: "partial"},
        inbox=[
            line(114, "delete iris"),
            line(115, "confirm"),
            line(116, "list"),
            line(117, "delete iris"),
            line(118, "confirm"),
            line(119, "stop bot-admin"),
            line(120, "confirm"),
        ],
    )
    replies, _, calls = run_admin(deploy, case)
    assert "incomplete" in replies[115] and project + "_bot-home" in replies[115], replies
    assert project + "_bot-state" not in replies[115], replies
    assert "iris · deletion incomplete" in replies[116], replies
    assert "Permanently deleted iris" in replies[118], replies
    assert removals(calls) == [project + "_" + key for key in ("bot-state", "bot-home", "bot-home", "session-state")], (
        calls
    )
    assert not (root / ".deleting-iris").exists()
