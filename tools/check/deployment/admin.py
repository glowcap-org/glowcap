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


OPENING = "1ff942b2-8291-4baa-973b-528b9e546cdc"
REOPENED = "7c1d4a52-0d43-4a8e-9f0b-3f2a6f1f6f10"


def admin_case(deploy):
    """Both host proofs share the same enrolled owner and untrusted peer."""
    deploy.call("up", "--image", "fixture:rooms")
    deploy.call("bots", "init", "scout")
    opening = OPENING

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
    deploy.controller_log = output.stderr
    return replies, lifecycle, calls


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


def recording_planner(deploy):
    """A planner that records the request it receives and proposes nothing."""
    seen = deploy.scratch / "unreadable-request.json"
    seen.unlink(missing_ok=True)
    planner = deploy.scratch / "unreadable fixture"
    planner.write_text(
        f"#!{sys.executable}\nimport sys\nopen({str(seen)!r}, 'w').write(sys.stdin.read())\nprint('SAY Nothing to change.')\n"
    )
    planner.chmod(0o700)
    return seen, planner


def retire(deploy, case, first):
    """Create iris and retire it as an interrupted deletion leaves it. Return its project."""
    project = enroll_iris(deploy, case, first)
    root = deploy.workspace / "bots"
    (root / "iris").rename(root / ".deleting-iris")
    return project


def admin_plans(deploy, case):
    """A planner proposes a single action. Only a later owner reply may authorize it."""
    root = deploy.workspace / "bots"
    (root / "iris/instructions/role.md").write_text("Private host note")
    planner = deploy.scratch / "proposal fixture"
    # Escaping this valid message leaves room for only part of the context.
    follow_up = "What if I change my mind? " + '"' * 1930
    crowded = "Please stop iris for now. " + '"' * 1930
    responses = {
        "Can you make me a writer?": "PLAN create quill as Draft notes.",
        "Actually, just summarize.": "PLAN create quill as Summarize notes.",
        "Try two changes.": "PLAN create stray as Take notes.\nPLAN stop iris",
        "What can you do?": "CHECK iris",
        "I need someone to check the docs.": "PLAN create wren as Review the docs.",
        "Yes, go ahead. I don't need the files.": "PLAN remove wren",
        follow_up: "SAY You can restore wren later.",
        crowded: "PLAN stop iris",
        "Stop yourself.": "PLAN stop bot-admin",
        "How is irs?": "CHECK irs",
        "Think it over.": "PLAN stop iris",
        "Look again.": "CHECK iris",
    }
    scenario = deploy.scratch / "admin.json"
    planner.write_text(
        f"#!{sys.executable}\n"
        "import json, pathlib, sys\n"
        "request = json.load(sys.stdin)\n"
        "with pathlib.Path(__file__).with_suffix('.jsonl').open('a') as log:\n"
        "    print(json.dumps(request), file=log)\n"
        "if request['message'] == 'Think it over.':\n"
        f"    scenario = pathlib.Path({str(scenario)!r})\n"
        f"    scenario.write_text(scenario.read_text().replace({OPENING!r}, {REOPENED!r}))\n"
        "if request['observation'] is not None and request['message'] == 'How is irs?':\n"
        "    print('SAY ' + request['observation'])\n"
        "    sys.exit(0)\n"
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
        swap_on_lookup={47: "iris"},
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
            line(40, crowded),  # The same context as the follow-up, so its tools do not fit either.
            line(41, "cancel"),
            line(42, "Stop yourself."),
            line(43, "cancel"),
            line(44, "How is irs?"),
            line(45, "Think it over."),  # The owner's DM is replaced while the planner runs.
            line(46, "yes"),
            line(47, "Look again."),  # Another bot takes the name while the lookup runs.
            line(48, "stop bot-admin"),
            line(49, "confirm"),
        ],
    )
    replies, lifecycle, calls = run_admin(deploy, case, planner)
    requests = [json.loads(row) for row in planner.with_suffix(".jsonl").read_text().splitlines()]
    assert [request["message"] for request in requests if request["observation"] is None] == list(responses)
    assert len(requests) == len(responses) + 2
    # A lookup that ends on another bot under the same name never reaches the planner.
    looked_again = requests.pop()
    assert looked_again["message"] == "Look again." and looked_again["observation"] is None, looked_again
    assert "couldn’t make a plan" in replies[47], replies
    # A plan that outlives the owner's DM is dropped unanswered, and nothing waits for a confirmation.
    assert requests.pop()["message"] == "Think it over."
    assert not replies[45] and "No matching confirmation" in replies[46], replies
    assert "dropped a planner result because its direct message closed or was replaced" in deploy.controller_log
    # A lookup of a name the controller does not manage answers that, as a direct `status` does.
    looked_up = requests.pop()
    assert looked_up["observation"] == "Unknown bot. Send list to see managed names.", looked_up
    assert requests.pop()["message"] == "How is irs?"
    assert "Unknown bot. Send list to see managed names." in replies[44], replies
    # A planner whose tools did not fit still proposes for a bot the owner named, and it can propose stopping the controller.
    assert requests.pop()["message"] == "Stop yourself."
    assert requests.pop()["tools"] is None
    assert "stop iris" in replies[40] and "Should I go ahead?" in replies[40], replies
    assert (
        "stop bot-admin" in replies[42] and "couldn’t make a plan" not in replies[42] and "Cancelled" in replies[43]
    ), replies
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
    assert "Cancelled" in replies[41]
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
        (49, "bot-admin", "down"),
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


def delete_planner(deploy):
    """A planner that proposes deleting whichever of iris and scout the message names."""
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
    return planner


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
    planner = delete_planner(deploy)
    case.update(
        rebind={59: "iris", 92: "scout"},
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
            line(71, "Confirm"),  # As a phone sends it.
            line(72, "restore iris"),
            line(90, "remove ghost"),
            line(91, "remove scout"),
            line(92, "yes"),  # The fixture rebinds scout as this approval is read.
            line(73, "stop bot-admin"),
            line(74, "confirm"),
        ],
    )
    replies, lifecycle, calls = run_admin(deploy, case, planner)
    assert all("host grant" in replies[i] for i in range(48, 51)), replies
    assert "No matching" in replies[52] and all("Send confirm" not in replies[i] for i in (53, 54)), replies
    assert "can’t delete myself" in replies[53] and "stop bot-admin" in replies[53], replies
    assert "permanently" in replies[55] and "exact confirmation code" in replies[56], replies
    assert "No matching" in replies[57] and "project of iris changed after you asked" in replies[59], replies
    causes = {
        61: "private volumes named for its project",
        63: "other labels",
        65: "still uses",
        67: "private volumes named",
    }
    assert all(causes[i] in replies[i] and "Nothing changed" in replies[i] for i in case["storage"]), replies
    # The log names the volume or the other project for the host operator.
    assert "the volume glowcap-member-iris-" in deploy.controller_log
    assert " lacks this project's Compose labels, the local driver or plain options\n" in deploy.controller_log
    assert 'a container of the Compose project "other" uses a volume of glowcap-member-iris-' in deploy.controller_log
    assert "Archived iris" in replies[69] and "Permanently deleted iris" in replies[71], replies
    assert "Unknown bot" in replies[72] and not iris.exists()
    # A proposal names a bot the controller can verify, and its approval holds only for that project.
    assert "can’t verify that managed bot" in replies[90] and "yes" not in replies[90], replies
    assert "This bot or its enrollment changed. Nothing changed on my end." in replies[92], replies
    assert (root / "scout/project-id").exists()
    assert lifecycle == [(69, "iris", "down"), (71, "iris", "down"), (74, "bot-admin", "down")], lifecycle
    project = "glowcap-member-iris-" + "b" * 32
    removed = [a for a in calls if a[:2] == ["volume", "rm"]]
    assert removed == [["volume", "rm", f"{project}_{key}"] for key in ("bot-state", "bot-home", "session-state")]
    return case
