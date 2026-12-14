"""The host leaves files the controller cannot trust, or changes them while it works, and nothing is deleted."""

import json
import shutil

from .admin import enroll_iris, line, recording_planner, removals, retire, run_admin
from .recovery import recovery_case, retired_record_refusal


def withdrawn_grant(deploy, case):
    """Each point where the controller rereads the grant refuses with its own words and leaves the data."""
    root = deploy.workspace / "bots"
    # Only `admin-delete` goes, so the refusal is the grant's and not a changed project.
    grant = str(root / "iris/admin-delete")
    before = "management permissions"
    stages = (
        (400, {"on_dismiss": {"404": ["iris/admin-delete"]}}, before, False),
        (430, {"ungrant_when": {"434": "before_stop"}, "grant_path": grant}, before, False),
        (
            410,
            {"ungrant_when": {"414": "down"}},
            "The bot stopped, but its permissions changed. I left the data in place.",
            True,
        ),
        (
            420,
            {"ungrant_when": {"424": "after_stop"}, "grant_path": grant},
            "This project changed after stopping. I left the data in place.",
            True,
        ),
    )
    for first, fault, words, stopped in stages:
        enroll_iris(deploy, case, first)
        gone = list(case["removed"])
        confirm = first + 4
        case.update(
            fault,
            inbox=[
                line(first + 3, "delete iris"),
                line(confirm, "confirm"),
                line(first + 5, "stop bot-admin"),
                line(first + 6, "confirm"),
            ],
        )
        replies, lifecycle, calls = run_admin(deploy, case)
        for key in fault:
            case.pop(key)
        assert words in replies[confirm], replies
        assert not (root / "iris/admin-delete").exists() and (root / "iris/project-id").exists(), replies
        assert not (root / ".deleting-iris").exists(), replies
        assert not removals(calls) and case["removed"] == gone, calls
        assert ((confirm, "iris", "down") in lifecycle) == stopped, lifecycle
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
    """The host withdraws the deletion grant, damages a retired record, or restores a bot directory beside a retired one."""
    case = recovery_case(deploy)
    case.update(
        storage={}, missing=[], inbox=[line(250, "create wren"), line(251, "stop bot-admin"), line(252, "confirm")]
    )
    run_admin(deploy, case)
    for scenario in (withdrawn_grant, oversized_record, record_directory, restored_twin, twin_after_proposal):
        scenario(deploy, case)
