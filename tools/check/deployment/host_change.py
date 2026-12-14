"""The host leaves files the controller cannot trust, or changes them while it works, and nothing is deleted."""

import json
import shutil

from .admin import enroll_iris, line, recording_planner, removals, retire, run_admin
from .recovery import neighbor_case, retired_record_refusal, skipped_as_root

RESTART = " Send start iris to run it again."


def withdrawn_grant(deploy, case, after_stop):
    """The controller reads the permission before the stop and again after the detached check, the last read before the rename. Each read refuses with the words for its real cause and leaves the data."""
    root = deploy.workspace / "bots"
    # Only `admin-delete` goes, so the refusal is the grant's and not a changed project.
    grant = str(root / "iris/admin-delete")
    access = str(root / "iris/admin-access")
    project_id = str(root / "iris/project-id")
    ungranted = "iris no longer meets what permanent deletion requires, a host grant and standard private storage, so nothing changed. Send delete iris again to check."
    unreadable = (
        "I can no longer read the files of iris, so nothing changed. Ask the host operator to check their permissions."
    )
    untaken = "The host has taken iris out of my management, so nothing changed. Send list to check."
    renamed = "The project of iris changed after you asked, so nothing changed. Send delete iris again for a new code."
    withdrawn = (
        "The bot stopped, but it no longer meets what permanent deletion requires, a host grant and standard private storage. I left the data in place."
        + RESTART
    )
    changed = "The bot stopped, but its project changed. I left the data in place."
    hidden = "The bot stopped, but I can no longer read its files. I left the data in place. Ask the host operator to check their permissions."
    unmanaged = "The bot stopped, but the host has taken iris out of my management. I left the data in place. Ask the host operator to start it again."
    stages = (
        (400, {"on_dismiss": {"404": ["iris/admin-delete"]}}, ungranted, False, "admin-delete"),
        (430, {"ungrant_when": {"434": "before_stop"}, "grant_path": grant}, ungranted, False, "admin-delete"),
        (520, {"ungrant_when": {"524": "before_stop"}, "grant_path": access}, untaken, False, "admin-access"),
        (
            530,
            {"ungrant_when": {"534": "before_stop"}, "grant_path": project_id, "grant_text": "c" * 32},
            renamed,
            False,
            None,
        ),
        # A file the controller reads for the grant becomes unreadable before the bot stops.
        (
            550,
            {"ungrant_when": {"554": "before_stop"}, "grant_path": str(root / "iris/bot.env"), "grant_mode": 0},
            unreadable,
            False,
            None,
        ),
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
        # A file the controller reads for the grant becomes unreadable after the bot stopped.
        (
            500,
            {"ungrant_when": {"504": "down"}, "grant_path": str(root / "iris/bot.env"), "grant_mode": 0},
            hidden + RESTART,
            True,
            None,
        ),
    )
    for first, fault, words, stopped, lost in stages:
        if stopped != after_stop:
            continue
        hides = "grant_mode" in fault
        if hides and skipped_as_root(f"lapse {first}", "root reads a mode 0000 file"):
            continue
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
        # Only the lapse the owner cannot see a cause for is in the host log.
        logged = "refused to delete iris: the controller cannot read one of its files under " in deploy.controller_log
        assert logged == hides, deploy.controller_log
        missing = "refused to delete iris: admin-delete is missing or is not a file\n" in deploy.controller_log
        assert missing == (lost == "admin-delete"), deploy.controller_log
        assert stopped or "nothing changed" in replies[confirm], replies
        assert ("Send start iris" in replies[confirm]) == (stopped and not out_of_management), replies
        if out_of_management:
            assert "outside my management permissions" in replies[first + 5], replies
            assert all(name != "iris" or verb != "up" for _, name, verb in lifecycle), lifecycle
        assert (root / "iris/project-id").exists(), replies
        assert lost is None or not (root / "iris" / lost).exists(), replies
        assert not (root / ".deleting-iris").exists(), replies
        assert not removals(calls) and case["removed"] == gone, calls
        assert ((confirm, "iris", "down") in lifecycle) == stopped, lifecycle
        (root / "iris/bot.env").chmod(0o600)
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
    assert "could not retire bots/iris (" in deploy.controller_log, deploy.controller_log
    assert "Ask the host operator to check the bots folder." + RESTART in replies[444], replies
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
    unfinished = "Deletion did not finish. Send list to check iris. If it says deletion incomplete, send delete iris to finish it. "
    assert replies[454].strip().endswith(unfinished + "If it says stopped, send start iris to run it again."), replies
    assert not removals(calls) and case["removed"] == gone, calls
    assert (root / ".deleting-iris").is_dir() and not (root / "iris").exists(), replies
    # A second attempt that meets the same refusal has no bot left to start, and its reply offers none.
    case.update(
        stopped=True,
        lock_after_stop=dict(path=str(root), mode=0o300),
        inbox=[line(457, "delete iris"), line(458, "confirm"), line(459, "stop bot-admin"), line(460, "confirm")],
    )
    try:
        replies, _, calls = run_admin(deploy, case)
    finally:
        root.chmod(0o700)
        case.pop("lock_after_stop")
        case.pop("stopped")
    assert "Finishing the deletion of iris" in replies[458] and replies[458].strip().endswith(unfinished.strip()), (
        replies
    )
    assert "start" not in replies[458] and not removals(calls) and (root / ".deleting-iris").is_dir(), replies
    case.update(
        inbox=[
            line(470, "list"),
            line(471, "delete iris"),
            line(472, "confirm"),
            line(473, "stop bot-admin"),
            line(474, "confirm"),
        ]
    )
    replies, _, calls = run_admin(deploy, case)
    assert "iris · deletion incomplete" in replies[470], replies
    assert "Permanently deleted iris" in replies[472], replies
    assert len(removals(calls)) == 3 and not (root / ".deleting-iris").exists(), calls


def unsynced_archived(deploy, case):
    """An archived bot whose deletion does not finish is told what `list` will say, and never to start it."""
    if skipped_as_root("unsynced_archived", "root reads a directory with no read bit"):
        return
    root = deploy.workspace / "bots"
    enroll_iris(deploy, case, 700)
    case.update(
        inbox=[line(703, "remove iris"), line(704, "confirm"), line(705, "stop bot-admin"), line(706, "confirm")]
    )
    replies, _, _ = run_admin(deploy, case)
    assert "Archived iris" in replies[704], replies
    gone = list(case["removed"])
    case.update(
        lock_after_stop=dict(path=str(root), mode=0o300),
        inbox=[line(713, "delete iris"), line(714, "confirm"), line(715, "stop bot-admin"), line(716, "confirm")],
    )
    try:
        replies, _, calls = run_admin(deploy, case)
    finally:
        root.chmod(0o700)
        case.pop("lock_after_stop")
    unfinished = "Deletion did not finish. Send list to check iris. If it says deletion incomplete, send delete iris to finish it. "
    assert replies[714].strip().endswith(unfinished + "If it still says archived, nothing was removed."), replies
    assert "start" not in replies[714], replies
    assert not removals(calls) and case["removed"] == gone, calls
    assert (root / ".deleting-iris").is_dir() and not (root / "iris").exists(), replies
    case.update(
        inbox=[line(721, "delete iris"), line(722, "confirm"), line(723, "stop bot-admin"), line(724, "confirm")]
    )
    replies, _, calls = run_admin(deploy, case)
    assert "Permanently deleted iris" in replies[722], replies
    assert not (root / ".deleting-iris").exists(), calls


def retry_words(deploy, case):
    """A deletion refused for a busy bot, a volume that changed, a status it cannot read or a stop that failed names `delete iris` as the retry, since its code is spent."""
    root = deploy.workspace / "bots"
    enroll_iris(deploy, case, 560)
    gone = list(case["removed"])
    case.update(
        busy=[564],
        storage={"566": "vanished"},
        unreported={"568": 1, "570": 2},
        down_fails=[572],
        inbox=[
            line(563, "delete iris"),
            line(564, "confirm"),
            line(565, "delete iris"),
            line(566, "confirm"),
            line(567, "delete iris"),
            line(568, "confirm"),
            line(569, "delete iris"),
            line(570, "confirm"),
            line(571, "delete iris"),
            line(572, "confirm"),
            line(573, "help"),
            line(574, "stop bot-admin"),
            line(575, "confirm"),
        ],
    )
    replies, lifecycle, calls = run_admin(deploy, case)
    case["busy"] = []
    case.pop("unreported")
    case.pop("down_fails")
    unverified = "I could not verify iris is idle, so nothing changed. Check list, then send delete iris again."
    assert unverified in replies[568] and unverified in replies[570], replies
    assert "This bot is busy. Wait for its work to finish, then send delete iris again." in replies[564], replies
    assert "A volume changed while I was checking it. Nothing changed. Send delete iris again." in replies[566], replies
    assert "the request" not in replies[564] + replies[566], replies
    unstopped = "I couldn't stop iris, so I removed nothing. Send list to check it, then send delete iris again."
    assert unstopped in replies[572] and "couldn't confirm completion" not in replies[572], replies
    assert "could not stop iris before its deletion (" in deploy.controller_log, deploy.controller_log
    assert "use delete NAME" in replies[573] and "Start each command with a lowercase word." in replies[573], replies
    assert not removals(calls) and case["removed"] == gone, calls
    assert (root / "iris/project-id").exists() and not (root / ".deleting-iris").exists(), replies
    # The only stop the controller tried is the one Compose refused.
    assert [entry for entry in lifecycle if entry[1] == "iris"] == [(572, "iris", "down")], lifecycle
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
    assert (
        "iris just started, so nothing changed. Send delete iris again if you still want it deleted." in replies[464]
    ), replies
    assert (root / "iris/project-id").exists() and not (root / ".deleting-iris").exists(), replies
    assert not removals(calls) and case["removed"] == gone, calls
    assert all(name != "iris" for _, name, _ in lifecycle), lifecycle
    shutil.rmtree(root / "iris")


def restarted_after_stop(deploy, case):
    """A bot that starts while the detached volumes are checked keeps its data, and nothing is removed."""
    root = deploy.workspace / "bots"
    enroll_iris(deploy, case, 540)
    gone = list(case["removed"])
    case.update(
        start_after_stop="iris",
        inbox=[line(543, "delete iris"), line(544, "confirm"), line(545, "stop bot-admin"), line(546, "confirm")],
    )
    replies, lifecycle, calls = run_admin(deploy, case)
    case.pop("start_after_stop")
    assert "A container still uses one of this bot's volumes." in replies[544], replies
    assert "I left the data in place." in replies[544], replies
    assert (root / "iris/project-id").exists() and not (root / ".deleting-iris").exists(), replies
    assert not removals(calls) and case["removed"] == gone, calls
    assert [verb for _, name, verb in lifecycle if name == "iris"] == ["down"], lifecycle
    shutil.rmtree(root / "iris")


def unmanaged_refusal(deploy, case):
    """A refusal after the bot stopped, once the host took it out of management, sends the owner to the host operator and not to `start`."""
    root = deploy.workspace / "bots"
    enroll_iris(deploy, case, 580)
    gone = list(case["removed"])
    case.update(
        start_after_stop="iris",
        ungrant_when={"584": "after_stop"},
        grant_path=str(root / "iris/admin-access"),
        inbox=[line(583, "delete iris"), line(584, "confirm"), line(585, "stop bot-admin"), line(586, "confirm")],
    )
    replies, _, calls = run_admin(deploy, case)
    for key in ("start_after_stop", "ungrant_when", "grant_path"):
        case.pop(key)
    assert "A container still uses one of this bot's volumes." in replies[584], replies
    assert "I left the data in place." in replies[584], replies
    assert replies[584].strip().endswith("Ask the host operator to start it again."), replies
    assert "Send start" not in replies[584], replies
    assert not removals(calls) and case["removed"] == gone, calls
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


TWIN = "A bot directory named iris exists beside its unfinished deletion. I remove nothing while both exist."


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
    # The log gives the host operator the same cause, and no other.
    twin = "bots/.deleting-iris has a bot directory of the same name beside it\n"
    assert "refused to finish deleting iris: " in deploy.controller_log and twin in deploy.controller_log
    assert "cannot read one of its files" not in deploy.controller_log, deploy.controller_log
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


def archived_without_grant(deploy, case):
    """A bot without the grant is refused with the words for what it is: an archived bot stays archived and is not offered archiving."""
    root = deploy.workspace / "bots"
    enroll_iris(deploy, case, 600)
    gone = list(case["removed"])
    (root / "iris/notes").write_text("the host operator's own file")
    case.update(
        on_dismiss={603: ["iris/notes", "iris/admin-delete"]},
        inbox=[
            line(602, "delete iris"),
            line(603, "delete iris"),
            line(604, "remove iris"),
            line(605, "confirm"),
            line(606, "delete iris"),
            line(607, "stop bot-admin"),
            line(608, "confirm"),
        ],
    )
    replies, _, calls = run_admin(deploy, case)
    requires = (
        "Permanent deletion requires a host grant and standard private storage, which the host operator sets up. "
    )
    assert replies[603].strip() == requires + "Send remove iris to archive it instead.", replies
    # A granted bot with a file of the host operator's own is refused in the same words, and the log names the file.
    assert replies[602] == replies[603], replies
    outside = "refused to delete iris: the member directory or its instructions folder holds an entry outside the standard set: notes\n"
    assert outside in deploy.controller_log, deploy.controller_log
    assert "refused to delete iris: admin-delete is missing or is not a file\n" in deploy.controller_log
    assert "iris" in replies[605] and "Archived iris" in replies[605], replies
    assert replies[606].strip() == requires + "This bot stays archived.", replies
    assert not removals(calls) and case["removed"] == gone, calls
    shutil.rmtree(root / "iris")


def archived_withdrawn_grant(deploy, case):
    """The host withdraws the grant or management while a deletion stops an archived bot. The reply says how the bot is left and offers no `start`."""
    root = deploy.workspace / "bots"
    still = "The bot is still archived, but it no longer meets what permanent deletion requires, a host grant and standard private storage. I left the data in place."
    taken = "The host has taken iris out of my management. I left the data in place."
    for first, lost, words in ((620, "admin-delete", still), (640, "admin-access", taken)):
        enroll_iris(deploy, case, first)
        gone = list(case["removed"])
        confirm = first + 6
        case.update(
            ungrant_when={str(confirm): "down"},
            grant_path=str(root / "iris" / lost),
            inbox=[
                line(first + 3, "remove iris"),
                line(first + 4, "confirm"),
                line(first + 5, "delete iris"),
                line(confirm, "confirm"),
                line(first + 7, "list"),
                line(first + 8, "stop bot-admin"),
                line(first + 9, "confirm"),
            ],
        )
        replies, lifecycle, calls = run_admin(deploy, case)
        case.pop("ungrant_when")
        case.pop("grant_path")
        assert replies[confirm].strip().endswith(words), replies
        assert "Send start" not in replies[confirm] and "Ask the host operator" not in replies[confirm], replies
        assert (confirm, "iris", "down") in lifecycle, lifecycle
        assert (root / "iris/project-id").exists() and not (root / ".deleting-iris").exists(), replies
        assert not removals(calls) and case["removed"] == gone, calls
        if lost == "admin-delete":
            assert "iris · archived" in replies[first + 7], replies
        shutil.rmtree(root / "iris")


def archived_unmanaged_refusal(deploy, case):
    """An archived bot the host takes out of management while a refused deletion stops it is not called archived."""
    root = deploy.workspace / "bots"
    enroll_iris(deploy, case, 740)
    case.update(
        inbox=[line(743, "remove iris"), line(744, "confirm"), line(745, "stop bot-admin"), line(746, "confirm")]
    )
    replies, _, _ = run_admin(deploy, case)
    assert "Archived iris" in replies[744], replies
    gone = list(case["removed"])
    case.update(
        start_after_stop="iris",
        ungrant_when={"754": "after_stop"},
        grant_path=str(root / "iris/admin-access"),
        inbox=[line(753, "delete iris"), line(754, "confirm"), line(755, "stop bot-admin"), line(756, "confirm")],
    )
    replies, _, calls = run_admin(deploy, case)
    for key in ("start_after_stop", "ungrant_when", "grant_path"):
        case.pop(key)
    assert replies[754].startswith("Checking") and "The bot was archived when you asked. " in replies[754], replies
    assert "A container still uses one of this bot's volumes." in replies[754], replies
    assert replies[754].strip().endswith("The host has since taken it out of my management."), replies
    assert "still archived" not in replies[754] and "start" not in replies[754], replies
    assert not removals(calls) and case["removed"] == gone, calls
    shutil.rmtree(root / "iris")


def host_change_before_stop(deploy):
    """The host withdraws the grant or management, hides the bot's files or changes the project before a deletion stops the bot."""
    withdrawn_grant(deploy, neighbor_case(deploy), False)


def host_change_after_stop(deploy):
    """The host withdraws the grant or management, hides the bot's files or changes the project after a deletion stopped the bot."""
    withdrawn_grant(deploy, neighbor_case(deploy), True)


def archived_bot(deploy):
    """A deletion of an archived bot that is refused or does not finish says how the bot is left, and never to start it."""
    case = neighbor_case(deploy)
    for scenario in (archived_without_grant, archived_withdrawn_grant, archived_unmanaged_refusal, unsynced_archived):
        scenario(deploy, case)


def host_files(deploy):
    """The host damages a record or restores a bot directory beside a retired one."""
    case = neighbor_case(deploy)
    for scenario in (oversized_record, record_directory, live_record_directory, restored_twin, twin_after_proposal):
        scenario(deploy, case)


def bot_activity(deploy):
    """The bot works, starts or loses a volume while its deletion is checked, or its retirement is refused or not durable, and nothing is removed."""
    case = neighbor_case(deploy)
    for scenario in (
        retry_words,
        restarted_during_check,
        restarted_after_stop,
        unmanaged_refusal,
        refused_rename,
        unsynced_rename,
    ):
        scenario(deploy, case)
