"""Deletion that Docker, the host or a crash interrupts, and the recovery that finishes it."""

import json
import shutil

from .admin import admin_case, delete_planner, line, run_admin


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


def retirement_recovery(deploy):
    """The tree, the client or the directory interrupts a deletion, and delete finishes it."""
    case = recovery_case(deploy)
    for scenario in (read_only_tree, killed_removal, stripped_directory, directory_remains):
        scenario(deploy, case)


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
    planner = delete_planner(deploy)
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


def read_only_tree(deploy, case):
    """A folder the controller cannot read refuses at once. A read-only one it owns is removed, and a plan reads busy meanwhile."""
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
    assert "Permanently deleted iris" in replies[129], replies
    assert not (root / "iris").exists() and not (root / ".deleting-iris").exists()
    held = json.loads(result.read_text())
    assert held["code"] != 0 and "Busy" in held["stderr"], held


def killed_removal(deploy, case):
    """A client killed in the first removal proves nothing was removed, so the name stays retired until delete finishes."""
    root = deploy.workspace / "bots"
    project = enroll_iris(deploy, case, 140)
    case.update(
        storage={142: "killed"},
        inbox=[
            line(141, "delete iris"),
            line(142, "confirm"),
            line(143, "list"),
            line(144, "delete iris"),
            line(145, "confirm"),
            line(146, "stop bot-admin"),
            line(147, "confirm"),
        ],
    )
    replies, _, calls = run_admin(deploy, case)
    assert "incomplete" in replies[142] and "back under its name" not in replies[142], replies
    assert "iris · deletion incomplete" in replies[143], replies
    assert "Permanently deleted iris" in replies[145], replies
    assert removals(calls) == [
        project + "_" + key for key in ("bot-state", "bot-state", "bot-home", "session-state")
    ], calls
    assert not (root / "iris").exists() and not (root / ".deleting-iris").exists()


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
    finally:
        root.chmod(0o700)
        case.pop("rm_chmod")
    assert "volumes are deleted" in replies[184] and "bots/.deleting-iris" in replies[184], replies
    assert "host operator" in replies[184] and "Send delete iris" in replies[184], replies
    assert "iris · deletion incomplete" in replies[185], replies
    assert "iris\n  deletion incomplete. Send delete iris to bot-admin" in status, status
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
