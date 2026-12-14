"""The host leaves files the controller cannot trust, or changes them while it works, and nothing is deleted."""

import json
import shutil

from .admin import enroll_iris, line, recording_planner, removals, retire, run_admin
from .recovery import neighbor_case, retired_record_refusal, skipped_as_root

RESTART = " Send start iris to run it again."


def withdrawn_grant(deploy, case):
    """Each point where the controller rereads the permission refuses with the words for its real cause and leaves the data."""
    root = deploy.workspace / "bots"
    # Only `admin-delete` goes, so the refusal is the grant's and not a changed project.
    grant = str(root / "iris/admin-delete")
    access = str(root / "iris/admin-access")
    project_id = str(root / "iris/project-id")
    before = "management permissions"
    withdrawn = "The bot stopped, but its deletion permission was withdrawn. I left the data in place." + RESTART
    changed = "The bot stopped, but its project changed. I left the data in place."
    unmanaged = "The bot stopped, but the host has taken iris out of my management. I left the data in place. Ask the host operator to start it again."
    stages = (
        (400, {"on_dismiss": {"404": ["iris/admin-delete"]}}, before, False, "admin-delete"),
        (430, {"ungrant_when": {"434": "before_stop"}, "grant_path": grant}, before, False, "admin-delete"),
        (410, {"ungrant_when": {"414": "down"}}, withdrawn, True, "admin-delete"),
        (420, {"ungrant_when": {"424": "after_stop"}, "grant_path": grant}, withdrawn, True, "admin-delete"),
        (470, {"ungrant_when": {"474": "down"}, "grant_path": access}, unmanaged, True, "admin-access"),
        (480, {"ungrant_when": {"484": "after_stop"}, "grant_path": access}, unmanaged, True, "admin-access"),
        (
            490,
            {"ungrant_when": {"494": "after_stop"}, "grant_path": project_id, "grant_text": "c" * 32},
            changed + RESTART,
            True,
            None,
        ),
    )
    for first, fault, words, stopped, lost in stages:
        enroll_iris(deploy, case, first)
        gone = list(case["removed"])
        confirm = first + 4
        # A bot the host took out of management answers `start` with its own refusal.
        out_of_management = lost == "admin-access"
        case.update(
            fault,
            inbox=[
                line(first + 3, "delete iris"),
                line(confirm, "confirm"),
                *([line(first + 5, "start iris")] if out_of_management else []),
                line(first + 6, "stop bot-admin"),
                line(first + 7, "confirm"),
            ],
        )
        replies, lifecycle, calls = run_admin(deploy, case)
        for key in fault:
            case.pop(key)
        assert words in replies[confirm], replies
        assert ("Send start iris" in replies[confirm]) == (stopped and not out_of_management), replies
        if out_of_management:
            assert "outside my management permissions" in replies[first + 5], replies
            assert all(name != "iris" or verb != "up" for _, name, verb in lifecycle), lifecycle
        assert (root / "iris/project-id").exists(), replies
        assert lost is None or not (root / "iris" / lost).exists(), replies
        assert not (root / ".deleting-iris").exists(), replies
        assert not removals(calls) and case["removed"] == gone, calls
        assert ((confirm, "iris", "down") in lifecycle) == stopped, lifecycle
        shutil.rmtree(root / "iris")


def refused_rename(deploy, case):
    """A bots directory the controller cannot rename in leaves the bot stopped, and the reply says nothing was removed."""
    if skipped_as_root("refused_rename", "root renames in a mode 0500 directory"):
        return
    root = deploy.workspace / "bots"
    enroll_iris(deploy, case, 440)
    gone = list(case["removed"])
    case.update(
        lock_after_stop=dict(path=str(root), mode=0o500),
        inbox=[
            line(443, "delete iris"),
            line(444, "confirm"),
            line(445, "list"),
            line(446, "stop bot-admin"),
            line(447, "confirm"),
        ],
    )
    try:
        replies, _, calls = run_admin(deploy, case)
    finally:
        root.chmod(0o700)
        case.pop("lock_after_stop")
    assert "its folder on the host could not be retired, so nothing was removed" in replies[444], replies
    assert "Ask the host operator to check the permissions of the bots folder." + RESTART in replies[444], replies
    assert "Deletion did not finish" not in replies[444], replies
    assert (root / "iris/project-id").exists() and not (root / ".deleting-iris").exists(), replies
    assert not removals(calls) and case["removed"] == gone, calls
    assert "iris · stopped" in replies[445] and "deletion incomplete" not in replies[445], replies
    shutil.rmtree(root / "iris")


def unsynced_rename(deploy, case):
    """A rename the controller cannot make durable removes no volume, and a later session finishes the deletion."""
    if skipped_as_root("unsynced_rename", "root reads a directory with no read bit"):
        return
    root = deploy.workspace / "bots"
    enroll_iris(deploy, case, 450)
    gone = list(case["removed"])
    # Mode 0o300 lets the rename succeed and refuses the read the directory sync needs.
    case.update(
        lock_after_stop=dict(path=str(root), mode=0o300),
        inbox=[line(453, "delete iris"), line(454, "confirm"), line(455, "stop bot-admin"), line(456, "confirm")],
    )
    try:
        replies, _, calls = run_admin(deploy, case)
    finally:
        root.chmod(0o700)
        case.pop("lock_after_stop")
    assert "Deletion did not finish. Send list to check iris." in replies[454], replies
    assert not removals(calls) and case["removed"] == gone, calls
    assert (root / ".deleting-iris").is_dir() and not (root / "iris").exists(), replies
    case.update(
        inbox=[
            line(460, "list"),
            line(461, "delete iris"),
            line(462, "confirm"),
            line(463, "stop bot-admin"),
            line(464, "confirm"),
        ]
    )
    replies, _, calls = run_admin(deploy, case)
    assert "iris · deletion incomplete" in replies[460], replies
    assert "Permanently deleted iris" in replies[462], replies
    assert len(removals(calls)) == 3 and not (root / ".deleting-iris").exists(), calls


def retry_words(deploy, case):
    """A deletion refused for a busy bot or a volume that changed names `delete iris` as the retry, since its code is spent."""
    root = deploy.workspace / "bots"
    enroll_iris(deploy, case, 500)
    gone = list(case["removed"])
    case.update(
        busy=[504],
        storage={"506": "vanished"},
        inbox=[
            line(503, "delete iris"),
            line(504, "confirm"),
            line(505, "delete iris"),
            line(506, "confirm"),
            line(507, "stop bot-admin"),
            line(508, "confirm"),
        ],
    )
    replies, lifecycle, calls = run_admin(deploy, case)
    case["busy"] = []
    assert "This bot is busy. Wait for its work to finish, then send delete iris again." in replies[504], replies
    assert "A volume changed while I was checking it. Nothing changed. Send delete iris again." in replies[506], replies
    assert "the request" not in replies[504] + replies[506], replies
    assert not removals(calls) and case["removed"] == gone, calls
    assert (root / "iris/project-id").exists() and not (root / ".deleting-iris").exists(), replies
    assert all(name != "iris" for _, name, _ in lifecycle), lifecycle
    shutil.rmtree(root / "iris")


def restarted_during_check(deploy, case):
    """A bot that starts while its volumes are checked is not stopped, so nothing is removed."""
    root = deploy.workspace / "bots"
    enroll_iris(deploy, case, 460)
    gone = list(case["removed"])
    case["running"]["iris"] = False
    case.update(
        start_on_check={"464": "iris"},
        inbox=[line(463, "delete iris"), line(464, "confirm"), line(465, "stop bot-admin"), line(466, "confirm")],
    )
    replies, lifecycle, calls = run_admin(deploy, case)
    case.pop("start_on_check")
    assert "This bot just started. Check its status before trying again." in replies[464], replies
    assert (root / "iris/project-id").exists() and not (root / ".deleting-iris").exists(), replies
    assert not removals(calls) and case["removed"] == gone, calls
    assert all(name != "iris" for _, name, _ in lifecycle), lifecycle
    shutil.rmtree(root / "iris")


def oversized_record(deploy, case):
    """A retired project-id past the read limit blocks only its own name."""
    retire(deploy, case, 380)
    staged = deploy.workspace / "bots/.deleting-iris"
    (staged / "project-id").write_text("a" * (1024 * 1024))
    retired_record_refusal(deploy, case, 390)
    shutil.rmtree(staged)


def record_directory(deploy, case):
    """A retired project-id that is a directory blocks only its own name, and list names the other bots."""
    retire(deploy, case, 400)
    staged = deploy.workspace / "bots/.deleting-iris"
    (staged / "project-id").unlink()
    (staged / "project-id").mkdir()
    retired_record_refusal(deploy, case, 410)
    shutil.rmtree(staged)


def live_record_directory(deploy, case):
    """A live project-id that is a directory takes only its own bot out of management, and list and the planner still serve iris."""
    root = deploy.workspace / "bots"
    enroll_iris(deploy, case, 510)
    record = root / "wren/project-id"
    saved = record.read_text()
    record.unlink()
    record.mkdir()
    seen, planner = recording_planner(deploy)
    case.update(
        inbox=[line(513, "list"), line(514, "How are my bots?"), line(515, "stop bot-admin"), line(516, "confirm")]
    )
    try:
        replies, _, _ = run_admin(deploy, case, planner)
    finally:
        record.rmdir()
        record.write_text(saved)
    assert "iris · idle" in replies[513], replies
    assert "Nothing to change." in replies[514] and "couldn't make a plan" not in replies[514], replies
    assert json.loads(seen.read_text())["tools"]["delete"] == ["iris"], seen.read_text()
    shutil.rmtree(root / "iris")


TWIN = "A bot directory named iris exists beside its unfinished deletion"


def restored_twin(deploy, case):
    """A bot directory restored beside its retired one belongs to the host: nothing is removed and nothing offers delete."""
    root = deploy.workspace / "bots"
    retire(deploy, case, 340)
    gone = list(case["removed"])
    shutil.copytree(root / ".deleting-iris", root / "iris")
    seen, planner = recording_planner(deploy)
    case.update(
        inbox=[
            line(343, "list"),
            line(344, "status iris"),
            line(345, "delete iris"),
            line(347, "create iris"),
            line(348, "remove iris"),
            line(349, "How are my bots?"),
            line(350, "stop bot-admin"),
            line(351, "confirm"),
        ]
    )
    replies, lifecycle, calls = run_admin(deploy, case, planner)
    assert TWIN in replies[343] and "Delete a member on the host" in replies[343], replies
    assert "Send delete iris" not in replies[343] and "iris · idle" not in replies[343], replies
    assert "wren · idle" in replies[343], replies
    for reply in (replies[344], replies[345], replies[347], replies[348]):
        assert TWIN in reply and "Delete a member on the host" in reply, replies
        assert "Send delete iris" not in reply and "Send confirm" not in reply, replies
    assert json.loads(seen.read_text())["tools"]["delete"] == ["wren"], seen.read_text()
    assert not removals(calls) and all(name != "iris" for _, name, _ in lifecycle), calls
    assert (root / "iris").is_dir() and (root / ".deleting-iris").is_dir() and case["removed"] == gone, replies
    shutil.rmtree(root / "iris")
    shutil.rmtree(root / ".deleting-iris")


def twin_after_proposal(deploy, case):
    """A bot directory restored between delete and confirm refuses the confirmation and removes nothing."""
    root = deploy.workspace / "bots"
    enroll_iris(deploy, case, 360)
    gone = list(case["removed"])
    case.update(
        copy_on_dismiss={"364": [["iris", ".deleting-iris"]]},
        inbox=[line(363, "delete iris"), line(364, "confirm"), line(365, "stop bot-admin"), line(366, "confirm")],
    )
    replies, lifecycle, calls = run_admin(deploy, case)
    case.pop("copy_on_dismiss")
    assert "Send confirm" in replies[363], replies
    assert TWIN in replies[364] and "Delete a member on the host" in replies[364], replies
    assert not removals(calls) and all(name != "iris" for _, name, _ in lifecycle), calls
    assert (root / "iris").is_dir() and (root / ".deleting-iris").is_dir() and case["removed"] == gone, replies
    shutil.rmtree(root / "iris")
    shutil.rmtree(root / ".deleting-iris")


def host_change(deploy):
    """The host withdraws the grant or management, changes the project or locks the bots directory while a deletion runs."""
    case = neighbor_case(deploy)
    for scenario in (withdrawn_grant, refused_rename):
        scenario(deploy, case)


def host_files(deploy):
    """The host damages a record or restores a bot directory beside a retired one."""
    case = neighbor_case(deploy)
    for scenario in (oversized_record, record_directory, live_record_directory, restored_twin, twin_after_proposal):
        scenario(deploy, case)


def bot_activity(deploy):
    """The bot works, starts or loses a volume while its deletion is checked, or its retirement is not durable, and nothing is removed."""
    case = neighbor_case(deploy)
    for scenario in (retry_words, restarted_during_check, unsynced_rename):
        scenario(deploy, case)
