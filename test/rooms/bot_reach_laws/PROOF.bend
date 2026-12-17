import Base
import ./LAWS.bend as L

def L.the_rules_admit_exactly_the_promised_reach(inbox, want):
  match inbox want:
    case True{} L.File{L.Read{}, L.Workdir{}}: {==}
    case True{} L.File{L.Read{}, L.Settings{}}: {==}
    case True{} L.File{L.Read{}, L.Home{}}: {==}
    case True{} L.File{L.Read{}, L.Inbox{}}: {==}
    case True{} L.File{L.Read{}, L.Outside{}}: {==}
    case True{} L.File{L.Write{}, L.Workdir{}}: {==}
    case True{} L.File{L.Write{}, L.Settings{}}: {==}
    case True{} L.File{L.Write{}, L.Home{}}: {==}
    case True{} L.File{L.Write{}, L.Inbox{}}: {==}
    case True{} L.File{L.Write{}, L.Outside{}}: {==}
    case True{} L.File{L.Edit{}, L.Workdir{}}: {==}
    case True{} L.File{L.Edit{}, L.Settings{}}: {==}
    case True{} L.File{L.Edit{}, L.Home{}}: {==}
    case True{} L.File{L.Edit{}, L.Inbox{}}: {==}
    case True{} L.File{L.Edit{}, L.Outside{}}: {==}
    case True{} L.Run{L.Own{}}: {==}
    case True{} L.Run{L.Peek{L.Workdir{}}}: {==}
    case True{} L.Run{L.Peek{L.Settings{}}}: {==}
    case True{} L.Run{L.Peek{L.Home{}}}: {==}
    case True{} L.Run{L.Peek{L.Inbox{}}}: {==}
    case True{} L.Run{L.Peek{L.Outside{}}}: {==}
    case True{} L.Run{L.Foreign{}}: {==}
    case True{} L.Other{}: {==}
    case False{} L.File{L.Read{}, L.Workdir{}}: {==}
    case False{} L.File{L.Read{}, L.Settings{}}: {==}
    case False{} L.File{L.Read{}, L.Home{}}: {==}
    case False{} L.File{L.Read{}, L.Inbox{}}: {==}
    case False{} L.File{L.Read{}, L.Outside{}}: {==}
    case False{} L.File{L.Write{}, L.Workdir{}}: {==}
    case False{} L.File{L.Write{}, L.Settings{}}: {==}
    case False{} L.File{L.Write{}, L.Home{}}: {==}
    case False{} L.File{L.Write{}, L.Inbox{}}: {==}
    case False{} L.File{L.Write{}, L.Outside{}}: {==}
    case False{} L.File{L.Edit{}, L.Workdir{}}: {==}
    case False{} L.File{L.Edit{}, L.Settings{}}: {==}
    case False{} L.File{L.Edit{}, L.Home{}}: {==}
    case False{} L.File{L.Edit{}, L.Inbox{}}: {==}
    case False{} L.File{L.Edit{}, L.Outside{}}: {==}
    case False{} L.Run{L.Own{}}: {==}
    case False{} L.Run{L.Peek{L.Workdir{}}}: {==}
    case False{} L.Run{L.Peek{L.Settings{}}}: {==}
    case False{} L.Run{L.Peek{L.Home{}}}: {==}
    case False{} L.Run{L.Peek{L.Inbox{}}}: {==}
    case False{} L.Run{L.Peek{L.Outside{}}}: {==}
    case False{} L.Run{L.Foreign{}}: {==}
    case False{} L.Other{}: {==}

def L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(turns, inbox):
  match turns inbox:
    case Nil{} True{}: {==}
    case L.Turn{told, L.File{L.Read{}, L.Workdir{}}} <> rest True{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, True{})
    case L.Turn{told, L.File{L.Read{}, L.Settings{}}} <> rest True{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, True{})
    case L.Turn{told, L.File{L.Read{}, L.Home{}}} <> rest True{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, True{})
    case L.Turn{told, L.File{L.Read{}, L.Inbox{}}} <> rest True{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, True{})
    case L.Turn{told, L.File{L.Read{}, L.Outside{}}} <> rest True{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, True{})
    case L.Turn{told, L.File{L.Write{}, L.Workdir{}}} <> rest True{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, True{})
    case L.Turn{told, L.File{L.Write{}, L.Settings{}}} <> rest True{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, True{})
    case L.Turn{told, L.File{L.Write{}, L.Home{}}} <> rest True{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, True{})
    case L.Turn{told, L.File{L.Write{}, L.Inbox{}}} <> rest True{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, True{})
    case L.Turn{told, L.File{L.Write{}, L.Outside{}}} <> rest True{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, True{})
    case L.Turn{told, L.File{L.Edit{}, L.Workdir{}}} <> rest True{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, True{})
    case L.Turn{told, L.File{L.Edit{}, L.Settings{}}} <> rest True{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, True{})
    case L.Turn{told, L.File{L.Edit{}, L.Home{}}} <> rest True{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, True{})
    case L.Turn{told, L.File{L.Edit{}, L.Inbox{}}} <> rest True{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, True{})
    case L.Turn{told, L.File{L.Edit{}, L.Outside{}}} <> rest True{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, True{})
    case L.Turn{told, L.Run{L.Own{}}} <> rest True{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, True{})
    case L.Turn{told, L.Run{L.Peek{L.Workdir{}}}} <> rest True{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, True{})
    case L.Turn{told, L.Run{L.Peek{L.Settings{}}}} <> rest True{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, True{})
    case L.Turn{told, L.Run{L.Peek{L.Home{}}}} <> rest True{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, True{})
    case L.Turn{told, L.Run{L.Peek{L.Inbox{}}}} <> rest True{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, True{})
    case L.Turn{told, L.Run{L.Peek{L.Outside{}}}} <> rest True{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, True{})
    case L.Turn{told, L.Run{L.Foreign{}}} <> rest True{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, True{})
    case L.Turn{told, L.Other{}} <> rest True{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, True{})
    case Nil{} False{}: {==}
    case L.Turn{told, L.File{L.Read{}, L.Workdir{}}} <> rest False{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, False{})
    case L.Turn{told, L.File{L.Read{}, L.Settings{}}} <> rest False{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, False{})
    case L.Turn{told, L.File{L.Read{}, L.Home{}}} <> rest False{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, False{})
    case L.Turn{told, L.File{L.Read{}, L.Inbox{}}} <> rest False{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, False{})
    case L.Turn{told, L.File{L.Read{}, L.Outside{}}} <> rest False{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, False{})
    case L.Turn{told, L.File{L.Write{}, L.Workdir{}}} <> rest False{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, False{})
    case L.Turn{told, L.File{L.Write{}, L.Settings{}}} <> rest False{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, False{})
    case L.Turn{told, L.File{L.Write{}, L.Home{}}} <> rest False{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, False{})
    case L.Turn{told, L.File{L.Write{}, L.Inbox{}}} <> rest False{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, False{})
    case L.Turn{told, L.File{L.Write{}, L.Outside{}}} <> rest False{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, False{})
    case L.Turn{told, L.File{L.Edit{}, L.Workdir{}}} <> rest False{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, False{})
    case L.Turn{told, L.File{L.Edit{}, L.Settings{}}} <> rest False{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, False{})
    case L.Turn{told, L.File{L.Edit{}, L.Home{}}} <> rest False{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, False{})
    case L.Turn{told, L.File{L.Edit{}, L.Inbox{}}} <> rest False{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, False{})
    case L.Turn{told, L.File{L.Edit{}, L.Outside{}}} <> rest False{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, False{})
    case L.Turn{told, L.Run{L.Own{}}} <> rest False{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, False{})
    case L.Turn{told, L.Run{L.Peek{L.Workdir{}}}} <> rest False{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, False{})
    case L.Turn{told, L.Run{L.Peek{L.Settings{}}}} <> rest False{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, False{})
    case L.Turn{told, L.Run{L.Peek{L.Home{}}}} <> rest False{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, False{})
    case L.Turn{told, L.Run{L.Peek{L.Inbox{}}}} <> rest False{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, False{})
    case L.Turn{told, L.Run{L.Peek{L.Outside{}}}} <> rest False{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, False{})
    case L.Turn{told, L.Run{L.Foreign{}}} <> rest False{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, False{})
    case L.Turn{told, L.Other{}} <> rest False{}: L.whatever_the_agent_is_told_everything_it_ran_is_within_the_reach(rest, False{})

def L.a_safe_bot_runs_its_own_commands(inbox):
  match inbox:
    case True{}: {==}
    case False{}: {==}

def L.a_safe_bot_reads_the_inbox_only_when_the_turn_has_one(inbox):
  match inbox:
    case True{}: {==}
    case False{}: {==}
