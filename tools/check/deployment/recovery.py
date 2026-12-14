"""Deletion that Docker, the host or a crash interrupts, and the recovery that finishes it."""

import json
import os
import shutil
import sys
from pathlib import Path

from .admin import admin_case, delete_planner, enroll_iris, line, recording_planner, removals, retire, run_admin


def recovery_case(deploy):
    """An enrolled owner and a managed scout, the starting point of every scenario here."""
    case = admin_case(deploy)
    (deploy.workspace / "bots/scout/admin-access").write_text("managed")
    return case


def refusal_recovery(deploy):
    """Docker refuses, or stops partway, and the owner finishes or undoes the deletion."""
    case = recovery_case(deploy)
    for scenario in (refused_removal, one_volume, no_volumes, interrupted_deletion, partial_removal):
        scenario(deploy, case)


def eligibility(deploy):
    """The controller refuses storage or files it cannot vouch for, and only for that bot."""
    case = recovery_case(deploy)
    for scenario in (fourth_volume, unreadable_grant):
        scenario(deploy, case)


def retirement_recovery(deploy):
    """The tree, the client or the directory interrupts a deletion, and delete finishes it."""
    case = recovery_case(deploy)
    for scenario in (read_only_tree, stripped_directory, unreadable_retirement, directory_remains):
        scenario(deploy, case)


def neighbor_case(deploy):
    """A deployment that already holds wren, so each scenario can show a refusal left the neighbor alone."""
    case = recovery_case(deploy)
    case.update(
        storage={}, missing=[], inbox=[line(250, "create wren"), line(251, "stop bot-admin"), line(252, "confirm")]
    )
    run_admin(deploy, case)
    return case


def record_recovery(deploy):
    """A retired directory's record, absent or unreadable, never breaks another request and is read against Docker."""
    case = neighbor_case(deploy)
    for scenario in (unreadable_record, invalid_record, retirement_file, held_without_record, neighbor_without_record):
        scenario(deploy, case)


def skipped_as_root(scenario, reason):
    """Say on stderr that root cannot exercise this scenario, and return whether to skip it."""
    if os.geteuid() != 0:
        return False
    print(f"skipped {scenario}: {reason}", file=sys.stderr)
    return True


def refused_removal(deploy, case):
    """A failed removal retires the name for good. The owner reads where it stands, and a later delete finishes."""
    root = deploy.workspace / "bots"
    planner = delete_planner(deploy)
    case.update(
        storage={78: "attached", 80: "lost", 85: "killed"},
        inbox=[
            line(75, "create iris"),
            line(76, "Permanently delete scout."),
            line(77, "delete iris"),
            line(78, "confirm"),
            line(79, "delete iris"),
            line(80, "confirm"),
            line(81, "list"),
            line(82, "create iris"),
            line(83, "status iris"),
            line(84, "delete iris"),
            line(85, "confirm"),
            line(86, "delete iris"),
            line(87, "confirm"),
            line(88, "stop bot-admin"),
            line(89, "confirm"),
        ],
    )
    replies, _, calls = run_admin(deploy, case, planner)
    # The planner's proposal reaches the owner's own refusal, never a planning failure.
    assert "host grant" in replies[76] and "couldn't make a plan" not in replies[76], replies
    assert "still uses" in replies[78] and "left the data in place" in replies[78], replies
    # Docker's refusal and a killed client prove nothing about the daemon, so the name stays retired.
    assert "Deletion of iris is incomplete" in replies[80] and "Send delete iris to finish it" in replies[80], replies
    assert "back under its name" not in replies[80] and "nothing was deleted" not in replies[80], replies
    assert "iris · deletion incomplete" in replies[81], replies
    assert "is incomplete" in replies[82] and "is incomplete" in replies[83], replies
    assert "still incomplete" in replies[85] and "host operator" in replies[85] and "controller" in replies[85], replies
    assert "Permanently deleted iris" in replies[87], replies
    # The refusal in the owner's words has its cause in the controller's log.
    assert "refused to delete scout: admin-delete is missing or is not a file" in deploy.controller_log, (
        deploy.controller_log
    )
    names = removals(calls)
    assert len(names) == 5 and names[0] == names[1] == names[2], names
    assert not (root / "iris").exists() and not (root / ".deleting-iris").exists()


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
            line(106, "remove iris"),
            line(107, "delete iris"),
            line(108, "confirm"),
            line(109, "list"),
            line(110, "stop bot-admin"),
            line(111, "confirm"),
        ],
    )
    assert "delete iris" in deploy.call("bots", "init", "iris", ok=False).stderr
    replies, lifecycle, calls = run_admin(deploy, case)
    assert "iris · deletion incomplete. Send delete iris to finish it." in replies[103], replies
    assert "is incomplete" in replies[104] and "is incomplete" in replies[105], replies
    assert not (root / "iris").exists()
    # A retired name takes only delete, and a refused verb issues no code.
    assert "is incomplete" in replies[106] and "Send delete iris" in replies[106], replies
    assert "Send confirm" not in replies[106], replies
    assert "Permanently deleted iris" in replies[108], replies
    assert removals(calls) == [project + "_bot-home", project + "_session-state"], calls
    assert "iris" not in replies[109] and not (root / ".deleting-iris").exists(), replies
    assert lifecycle == [(111, "bot-admin", "down")], lifecycle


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
    # The reply sends the host operator to the log, which names the volume Docker refused.
    assert f"docker volume rm {project}_bot-home for iris failed (" in deploy.controller_log, deploy.controller_log
    assert project + "_bot-state" not in replies[115], replies
    assert "iris · deletion incomplete" in replies[116], replies
    assert "Permanently deleted iris" in replies[118], replies
    assert removals(calls) == [project + "_" + key for key in ("bot-state", "bot-home", "bot-home", "session-state")], (
        calls
    )
    assert not (root / ".deleting-iris").exists()


def read_only_tree(deploy, case):
    """A folder the controller cannot read refuses at once. A read-only one it owns is removed, and a plan reads busy meanwhile."""
    if skipped_as_root("read_only_tree", "root reads a mode 0000 folder"):
        return
    root = deploy.workspace / "bots"
    enroll_iris(deploy, case, 121)
    cache = root / "iris/agent-home/cache"
    (cache / "pkg").mkdir(parents=True)
    (cache / "pkg/module.go").write_text("x")
    locked = root / "iris/agent-home/locked"
    locked.mkdir(mode=0o000)
    case.update(
        inbox=[line(124, "delete iris"), line(125, "confirm"), line(126, "stop bot-admin"), line(127, "confirm")]
    )
    try:
        replies, _, calls = run_admin(deploy, case)
    finally:
        locked.chmod(0o700)
    assert "couldn't read all of this bot's files" in replies[125] and "Nothing changed" in replies[125], replies
    assert "host operator" in replies[125] and not removals(calls) and (root / "iris").exists(), replies
    # The log names the folder for the host operator.
    assert "bots/iris/agent-home/locked (AccessDenied)\n" in deploy.controller_log, deploy.controller_log
    locked.rmdir()
    (cache / "pkg").chmod(0o555)
    cache.chmod(0o555)
    result = deploy.scratch / "plan-under-deletion.json"
    plan = [str(deploy.binary), "apps", "rooms", "deployment", "backup-plan", "--dir", str(deploy.workspace)]
    case.update(
        rm_hook=dict(argv=plan, result=str(result)),
        inbox=[line(128, "delete iris"), line(129, "confirm"), line(130, "stop bot-admin"), line(131, "confirm")],
    )
    replies, _, _ = run_admin(deploy, case)
    case.pop("rm_hook")
    assert "Permanently deleted iris" in replies[129], replies
    assert not (root / "iris").exists() and not (root / ".deleting-iris").exists()
    held = json.loads(result.read_text())
    assert held["code"] != 0 and "Busy" in held["stderr"], held


def stripped_directory(deploy, case):
    """A deletion resumes from project-id alone, however much else the host or an earlier attempt removed."""
    root = deploy.workspace / "bots"
    project = enroll_iris(deploy, case, 160)
    staged = root / ".deleting-iris"
    (root / "iris").rename(staged)
    for entry in staged.iterdir():
        if entry.name != "project-id":
            shutil.rmtree(entry) if entry.is_dir() else entry.unlink()
    (staged / "agent-home").mkdir()
    (staged / "agent-home/notes").write_text("leftover")
    (staged / "leftover").write_text("leftover")
    case.update(
        removed=[*case["removed"], project + "_bot-state", project + "_bot-home"],
        inbox=[
            line(163, "list"),
            line(164, "delete iris"),
            line(165, "confirm"),
            line(166, "list"),
            line(167, "stop bot-admin"),
            line(168, "confirm"),
        ],
    )
    replies, _, calls = run_admin(deploy, case)
    assert "iris · deletion incomplete" in replies[163], replies
    assert "Permanently deleted iris" in replies[165], replies
    assert removals(calls) == [project + "_session-state"], calls
    assert "iris" not in replies[166] and not staged.exists(), replies


def directory_remains(deploy, case):
    """With every volume gone and the directory stuck, the owner reads exactly that, the host sees it, and delete finishes."""
    if skipped_as_root("directory_remains", "root removes an entry from a mode 0500 directory"):
        return
    root = deploy.workspace / "bots"
    enroll_iris(deploy, case, 180)
    # The last removal leaves the bots directory unwritable, so its entry stays.
    case.update(
        rm_chmod=dict(after="session-state", path=str(root), mode=0o500),
        inbox=[
            line(183, "delete iris"),
            line(184, "confirm"),
            line(185, "list"),
            line(186, "stop bot-admin"),
            line(187, "confirm"),
        ],
    )
    try:
        replies, _, _ = run_admin(deploy, case)
        status = deploy.call("bots", "status").stdout
        named = deploy.call("bots", "status", "iris").stdout
    finally:
        root.chmod(0o700)
        case.pop("rm_chmod")
    assert "volumes are deleted" in replies[184] and "bots/.deleting-iris" in replies[184], replies
    stuck = [row for row in deploy.controller_log.splitlines() if "could not remove " in row]
    assert len(stuck) == 1 and "/bots/.deleting-iris (" in stuck[0], deploy.controller_log
    assert "host operator" in replies[184] and "Send delete iris" in replies[184], replies
    assert "iris · deletion incomplete" in replies[185], replies
    assert "iris\n  deletion incomplete. Send delete iris to bot-admin" in status, status
    assert named.startswith("iris\n  deletion incomplete.") and status.endswith(named), (named, status)
    # A host command on the retired name says why it has nothing to open.
    down = deploy.call("bots", "down", "iris", ok=False)
    assert down.returncode != 0 and "deleting iris did not finish" in down.stderr, down
    case.update(
        inbox=[
            line(188, "delete iris"),
            line(189, "confirm"),
            line(190, "list"),
            line(191, "stop bot-admin"),
            line(192, "confirm"),
        ]
    )
    replies, _, calls = run_admin(deploy, case)
    assert "Permanently deleted iris" in replies[189], replies
    assert not removals(calls) and not (root / ".deleting-iris").exists(), replies


def unreadable_grant(deploy, case):
    """A bot whose files the controller cannot read is not deletable, and every other request still works."""
    if skipped_as_root("unreadable_grant", "root reads a mode 0000 file"):
        return
    root = deploy.workspace / "bots"
    enroll_iris(deploy, case, 200)
    case.update(inbox=[line(203, "create wren"), line(204, "stop bot-admin"), line(205, "confirm")])
    run_admin(deploy, case)
    seen, planner = recording_planner(deploy)
    settings = root / "iris/bot.env"
    settings.chmod(0o000)
    case.update(
        inbox=[
            line(206, "delete iris"),
            line(207, "status iris"),
            line(208, "list"),
            line(209, "How are my bots?"),
            line(210, "delete wren"),
            line(211, "cancel"),
            line(212, "remove iris"),
            line(213, "confirm"),
            line(214, "stop bot-admin"),
            line(215, "confirm"),
        ]
    )
    try:
        replies, _, calls = run_admin(deploy, case, planner)
    finally:
        settings.chmod(0o600)
    assert "couldn't read this bot" in replies[206] and "host operator" in replies[206], replies
    assert "refused to delete iris: the controller cannot read one of its files under " in deploy.controller_log
    assert "Send confirm" not in replies[206], replies
    assert "iris · idle" in replies[207] and "iris · idle" in replies[208] and "wren · idle" in replies[208], replies
    tools = json.loads(seen.read_text())["tools"]
    assert tools["delete"] == ["wren"] and "iris" in tools["active"], tools
    assert "Send confirm" in replies[210], replies
    assert "Archived iris" in replies[213], replies
    assert not removals(calls) and (root / "iris").exists() and (root / "wren").exists(), calls


def unreadable_retirement(deploy, case):
    """Resuming walks the retired directory before it removes anything, so a folder the host locked refuses first."""
    if skipped_as_root("unreadable_retirement", "root searches a mode 0000 folder"):
        return
    root = deploy.workspace / "bots"
    enroll_iris(deploy, case, 220)
    staged = root / ".deleting-iris"
    (root / "iris").rename(staged)
    locked = staged / "agent-home/locked"
    locked.mkdir(mode=0o000)
    case.update(
        inbox=[line(223, "delete iris"), line(224, "confirm"), line(225, "stop bot-admin"), line(226, "confirm")]
    )
    try:
        replies, _, calls = run_admin(deploy, case)
    finally:
        if locked.exists():
            locked.chmod(0o700)
    assert "couldn't read all of this bot's files" in replies[224], replies
    assert "still incomplete, and I removed nothing this time" in replies[224], replies
    assert "Ask the host operator to check their permissions. Then send delete iris to finish it." in replies[224], (
        replies
    )
    assert not removals(calls) and staged.exists(), calls
    locked.rmdir()
    case.update(
        inbox=[line(227, "delete iris"), line(228, "confirm"), line(229, "stop bot-admin"), line(230, "confirm")]
    )
    replies, _, _ = run_admin(deploy, case)
    assert "Permanently deleted iris" in replies[228] and not staged.exists(), replies


def fourth_volume(deploy, case):
    """A model that declares a named volume beyond the three private ones refuses before anything is removed."""
    root = deploy.workspace / "bots"
    enroll_iris(deploy, case, 240)
    case.update(
        storage={243: "extra"},
        inbox=[
            line(242, "delete iris"),
            line(243, "confirm"),
            line(244, "delete iris"),
            line(245, "confirm"),
            line(246, "stop bot-admin"),
            line(247, "confirm"),
        ],
    )
    replies, _, _ = run_admin(deploy, case)
    assert "private volumes named for its project" in replies[243] and "Nothing changed" in replies[243], replies
    assert "Permanently deleted iris" in replies[245], replies
    assert not (root / "iris").exists()


UNUSABLE_RECORD = "holds a project-id the controller cannot read, or one that is not a project id"


def retired_record_refusal(deploy, case, first, fault=UNUSABLE_RECORD):
    """The retired record cannot be read: other requests behave, and delete iris points the host. The log says `fault`."""
    root = deploy.workspace / "bots"
    seen, planner = recording_planner(deploy)
    case.update(
        inbox=[
            line(first, "list"),
            line(first + 1, "status wren"),
            line(first + 2, "How are my bots?"),
            line(first + 3, "delete wren"),
            line(first + 4, "cancel"),
            line(first + 5, "delete iris"),
            line(first + 6, "create iris"),
            line(first + 7, "remove iris"),
            line(first + 8, "stop bot-admin"),
            line(first + 9, "confirm"),
        ]
    )
    replies, _, calls = run_admin(deploy, case, planner)
    assert "iris · deletion incomplete. The host operator can" in replies[first], replies
    assert "Send delete iris" not in replies[first] and "wren · idle" in replies[first], replies
    assert "wren · idle" in replies[first + 1], replies
    assert json.loads(seen.read_text())["tools"]["delete"] == ["wren"], seen.read_text()
    assert "Send confirm" in replies[first + 3], replies
    words = replies[first + 5]
    assert "can't read the project recorded for iris's unfinished deletion" in words, replies
    assert "Delete a member on the host" in words and "Send confirm" not in words, replies
    logged = [row for row in deploy.controller_log.splitlines() if "refused to" in row]
    assert len(logged) == 1 and logged[0].endswith("bots/.deleting-iris " + fault), deploy.controller_log
    for reply in (replies[first + 6], replies[first + 7]):
        assert "is incomplete" in reply and "Delete a member on the host" in reply, replies
        assert "Send delete iris" not in reply and "Send confirm" not in reply, replies
    assert not removals(calls) and (root / ".deleting-iris").exists() and (root / "wren").exists(), calls


def unreadable_record(deploy, case):
    if skipped_as_root("unreadable_record", "root reads a mode 0000 file"):
        return
    retire(deploy, case, 260)
    staged = deploy.workspace / "bots/.deleting-iris"
    (staged / "project-id").chmod(0o000)
    try:
        retired_record_refusal(deploy, case, 270)
    finally:
        if (staged / "project-id").exists():
            (staged / "project-id").chmod(0o600)
    shutil.rmtree(staged)


def invalid_record(deploy, case):
    retire(deploy, case, 280)
    staged = deploy.workspace / "bots/.deleting-iris"
    (staged / "project-id").write_text("not an id")
    retired_record_refusal(deploy, case, 290)
    shutil.rmtree(staged)


def retirement_file(deploy, case):
    """A regular file at the retired name still reserves it as an unfinished deletion, which only the host can finish."""
    staged = deploy.workspace / "bots/.deleting-iris"
    retire(deploy, case, 320)
    shutil.rmtree(staged)
    staged.write_text("not a directory")
    retired_record_refusal(deploy, case, 330, "is not a directory the controller can open")
    assert staged.is_file() and (deploy.workspace / "bots/wren").is_dir()
    staged.unlink()


def held_without_record(deploy, case):
    """Docker holds a volume a retired directory without project-id cannot name, so nothing is removed."""
    root = deploy.workspace / "bots"
    project = retire(deploy, case, 300)
    staged = root / ".deleting-iris"
    (staged / "project-id").unlink()
    case.update(
        held=[project + "_bot-state"],
        inbox=[line(303, "delete iris"), line(304, "confirm"), line(305, "stop bot-admin"), line(306, "confirm")],
    )
    replies, _, calls = run_admin(deploy, case)
    assert "still incomplete" in replies[304] and "Docker holds " + project + "_bot-state" in replies[304], replies
    assert "can't tell whether they are this bot's and I removed nothing" in replies[304], replies
    assert "does not record its project" in replies[304] and "Delete a member on the host" in replies[304], replies
    # The reply names a section of the members guide, so the guide holds that heading.
    guide = Path(__file__).resolve().parents[3] / "apps/rooms/web/deploy/members.md"
    assert "\n## Delete a member on the host\n" in guide.read_text(), guide
    assert not removals(calls) and staged.exists(), calls
    # The host removes the volume, and delete then ends.
    case.update(
        held=[],
        inbox=[line(307, "delete iris"), line(308, "confirm"), line(309, "stop bot-admin"), line(310, "confirm")],
    )
    replies, _, _ = run_admin(deploy, case)
    assert "Permanently deleted iris" in replies[308] and not staged.exists(), replies


def neighbor_without_record(deploy, case):
    """With no project-id and no volume of its own, the directory is removed, whatever a neighbor holds."""
    root = deploy.workspace / "bots"
    retire(deploy, case, 311)
    staged = root / ".deleting-iris"
    (staged / "project-id").unlink()
    neighbor = "glowcap-member-iris-2-" + "0123456789abcdef" * 2 + "_bot-state"
    case.update(
        held=[neighbor],
        inbox=[line(314, "delete iris"), line(315, "confirm"), line(316, "stop bot-admin"), line(317, "confirm")],
    )
    replies, _, calls = run_admin(deploy, case)
    assert "Permanently deleted iris" in replies[315], replies
    assert not removals(calls) and not staged.exists(), calls
