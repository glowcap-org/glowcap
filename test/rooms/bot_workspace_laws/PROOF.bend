import Base
import ./LAWS.bend as L

def L.selected_directory_is_exact_across_boundaries(events, bot, path):
  match events:
    case Nil{}:
      match bot:
        case L.Bot{L.Saved{choice, task}, route, process}: {==}
    case L.Visit{next} <> rest:
      match bot:
        case L.Bot{L.Saved{choice, task}, route, process}:
          L.selected_directory_is_exact_across_boundaries(rest, L.Bot{L.Saved{choice, task}, next, process}, path)
    case L.Restart{next} <> rest:
      match bot:
        case L.Bot{L.Saved{choice, task}, route, process}:
          L.selected_directory_is_exact_across_boundaries(rest, L.Bot{L.Saved{choice, task}, route, next}, path)

def L.clearing_uses_the_current_conversations_directory(events, bot, destination):
  match events:
    case Nil{}:
      match bot:
        case L.Bot{L.Saved{choice, task}, route, process}: {==}
    case L.Visit{next} <> rest:
      match bot:
        case L.Bot{L.Saved{choice, task}, route, process}:
          L.clearing_uses_the_current_conversations_directory(rest, L.Bot{L.Saved{choice, task}, next, process}, destination)
    case L.Restart{next} <> rest:
      match bot:
        case L.Bot{L.Saved{choice, task}, route, process}:
          L.clearing_uses_the_current_conversations_directory(rest, L.Bot{L.Saved{choice, task}, route, next}, destination)

def L.task_checkpoint_survives_boundaries_and_workspace_changes(events, bot, id, choice):
  match events:
    case Nil{}:
      match bot:
        case L.Bot{L.Saved{workdir, tasks}, route, process}: {==}
    case L.Visit{next} <> rest:
      match bot:
        case L.Bot{L.Saved{workdir, tasks}, route, process}:
          L.task_checkpoint_survives_boundaries_and_workspace_changes(rest, L.Bot{L.Saved{workdir, tasks}, next, process}, id, choice)
    case L.Restart{next} <> rest:
      match bot:
        case L.Bot{L.Saved{workdir, tasks}, route, process}:
          L.task_checkpoint_survives_boundaries_and_workspace_changes(rest, L.Bot{L.Saved{workdir, tasks}, route, next}, id, choice)

law nat_self:
  for +id: Nat
  {Nat.is_eq(id, id) == True{} : Bool}

def nat_self(id):
  match id:
    case 0n: {==}
    case 1n+tail: nat_self(tail)

def L.a_matching_revision_records_the_exact_body(bot, id, expected, body, matches):
  match bot:
    case L.Bot{L.Saved{workdir, tasks}, route, process}:
      +decision = Nat.is_eq(L.revision(L.lookup(tasks, id)), expected)
      +saved : L.Task = L.Checkpoint{1n+expected, body}
      Equal.trans(L.Task,
        L.lookup(L.update(decision, tasks, id, expected, body), id),
        L.choose_task(Nat.is_eq(id, id), saved, L.lookup(tasks, id)),
        saved,
        Equal.cong(Bool, L.Task, hit => L.lookup(L.update(hit, tasks, id, expected, body), id), decision, True{}, matches),
        Equal.cong(Bool, L.Task, hit => L.choose_task(hit, saved, L.lookup(tasks, id)), Nat.is_eq(id, id), True{}, nat_self(id)))

def L.a_stale_revision_preserves_all_tasks(bot, id, expected, body, query, stale):
  match bot:
    case L.Bot{L.Saved{workdir, tasks}, route, process}:
      Equal.cong(Bool, L.Task,
        hit => L.lookup(L.update(hit, tasks, id, expected, body), query),
        Nat.is_eq(L.revision(L.lookup(tasks, id)), expected), False{}, stale)

def L.a_saved_task_cannot_replace_another_task(bot, id, expected, body, query, matches, distinct):
  match bot:
    case L.Bot{L.Saved{workdir, tasks}, route, process}:
      +decision = Nat.is_eq(L.revision(L.lookup(tasks, id)), expected)
      +saved : L.Task = L.Checkpoint{1n+expected, body}
      Equal.trans(L.Task,
        L.lookup(L.update(decision, tasks, id, expected, body), query),
        L.choose_task(Nat.is_eq(id, query), saved, L.lookup(tasks, query)),
        L.lookup(tasks, query),
        Equal.cong(Bool, L.Task, hit => L.lookup(L.update(hit, tasks, id, expected, body), query), decision, True{}, matches),
        Equal.cong(Bool, L.Task, hit => L.choose_task(hit, saved, L.lookup(tasks, query)), Nat.is_eq(id, query), False{}, distinct))

def L.refused_directory_keeps_the_last_choice(bot, path):
  {==}

def L.remembered_authority_does_not_admit_a_task(grant):
  {==}

def L.a_replacement_grant_cannot_use_a_presented_handle(saved_grant, current_grant, distinct):
  distinct

def L.a_presented_handle_works_under_its_original_grant(grant):
  nat_self(grant)
