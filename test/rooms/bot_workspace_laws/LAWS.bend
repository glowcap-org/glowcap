import Base

# A path names a directory after the host has resolved and validated it.
# Route identities include the access and opening for direct conversations.
# Task handles and payloads are opaque. The model covers revision decisions
# after checkpoint authority is established under the same Rooms access.
# Saves assume capacity and represent the state after
# a completed write or a precommit refusal. Replaying an acknowledged
# revision and body returns the same state. The host owns byte and u64 bounds.
type Route is Data:
  Room{conversation: Nat}
  Direct{access: Nat, opening: Nat}

type Workdir is Data:
  Separate{}
  Selected{path: Nat}

type Directory is Data:
  Managed{route: Route}
  Project{path: Nat}

type Task is Data:
  Unrecorded{}
  Checkpoint{revision: Nat, body: Nat}

type Tasks is Data:
  Empty{}
  Row{id: Nat, value: Task, tail: Tasks}

type Saved is Data:
  Saved{workdir: Workdir, tasks: Tasks}

type Bot is Data:
  Bot{saved: Saved, route: Route, process: Nat}

type Boundary is Data:
  Visit{route: Route}
  Restart{process: Nat}

def cross(bot: Bot, event: Boundary) -> Bot:
  match bot:
    case Bot{saved, route, process}:
      match event:
        case Visit{next}: Bot{saved, next, process}
        case Restart{next}: Bot{saved, route, next}

def travel(+events: List<&2, Boundary>, +bot: Bot) -> Bot:
  match events:
    case Nil{}: bot
    case event <> rest: travel(rest, cross(bot, event))

def directory(bot: Bot) -> Directory:
  match bot:
    case Bot{Saved{workdir, _}, route, _}:
      match workdir:
        case Separate{}: Managed{route}
        case Selected{path}: Project{path}

def choose_task(hit: Bool, value: Task, tail: Task) -> Task:
  match hit:
    case True{}: value
    case False{}: tail

def lookup(+rows: Tasks, +query: Nat) -> Task:
  match rows:
    case Empty{}: Unrecorded{}
    case Row{id, value, tail}: choose_task(Nat.is_eq(id, query), value, lookup(tail, query))

def task(bot: Bot, id: Nat) -> Task:
  match bot:
    case Bot{Saved{_, tasks}, _, _}: lookup(tasks, id)

def revision(task: Task) -> Nat:
  match task:
    case Unrecorded{}: 0n
    case Checkpoint{at, _}: at

def update(hit: Bool, rows: Tasks, id: Nat, expected: Nat, body: Nat) -> Tasks:
  match hit:
    case False{}: rows
    case True{}: Row{id, Checkpoint{1n+expected, body}, rows}

# Decisions represent a completed setting write or a refusal before it.
def set_workdir(bot: Bot, choice: Workdir) -> Bot:
  match bot:
    case Bot{Saved{_, stored}, route, process}: Bot{Saved{choice, stored}, route, process}

def configure(bot: Bot, choice: Workdir, accepted: Bool) -> Bot:
  match accepted:
    case False{}: bot
    case True{}: set_workdir(bot, choice)

def save_task(bot: Bot, +id: Nat, +expected: Nat, body: Nat) -> Bot:
  match bot:
    case Bot{Saved{workdir, +tasks}, route, process}:
      Bot{Saved{workdir, update(Nat.is_eq(revision(lookup(tasks, id)), expected), tasks, id, expected, body)}, route, process}

law selected_directory_is_exact_across_boundaries:
  for +events: List<&2, Boundary>
  for +bot: Bot
  for +path: Nat
  {directory(travel(events, configure(bot, Selected{path}, True{}))) == Project{path} : Directory}

law clearing_uses_the_current_conversations_directory:
  for +events: List<&2, Boundary>
  for +bot: Bot
  for +route: Route
  {directory(cross(travel(events, configure(bot, Separate{}, True{})), Visit{route})) == Managed{route} : Directory}

law task_checkpoint_survives_boundaries_and_workspace_changes:
  for +events: List<&2, Boundary>
  for +bot: Bot
  for +id: Nat
  for +choice: Workdir
  {task(configure(travel(events, bot), choice, True{}), id) == task(bot, id) : Task}

law a_matching_revision_records_the_exact_body:
  for +bot: Bot
  for +id: Nat
  for +expected: Nat
  for +body: Nat
  for matches: {Nat.is_eq(revision(task(bot, id)), expected) == True{} : Bool}
  {task(save_task(bot, id, expected, body), id) == Checkpoint{1n+expected, body} : Task}

law a_stale_revision_preserves_all_tasks:
  for +bot: Bot
  for +id: Nat
  for +expected: Nat
  for +body: Nat
  for +query: Nat
  for stale: {Nat.is_eq(revision(task(bot, id)), expected) == False{} : Bool}
  {task(save_task(bot, id, expected, body), query) == task(bot, query) : Task}

law a_saved_task_cannot_replace_another_task:
  for +bot: Bot
  for +id: Nat
  for +expected: Nat
  for +body: Nat
  for +query: Nat
  for matches: {Nat.is_eq(revision(task(bot, id)), expected) == True{} : Bool}
  for distinct: {Nat.is_eq(id, query) == False{} : Bool}
  {task(save_task(bot, id, expected, body), query) == task(bot, query) : Task}

law refused_directory_keeps_the_last_choice:
  for +bot: Bot
  for +path: Nat
  {directory(configure(bot, Selected{path}, False{})) == directory(bot) : Directory}

# A valid handle from the current ask is distinct from one the agent recalls.
def may_continue(presented: Bool, saved_grant: Nat, current_grant: Nat) -> Bool:
  match presented:
    case False{}: False{}
    case True{}: Nat.is_eq(saved_grant, current_grant)

law remembered_authority_does_not_admit_a_task:
  for +grant: Nat
  {may_continue(False{}, grant, grant) == False{} : Bool}

law a_replacement_grant_cannot_use_a_presented_handle:
  for +saved_grant: Nat
  for +current_grant: Nat
  for distinct: {Nat.is_eq(saved_grant, current_grant) == False{} : Bool}
  {may_continue(True{}, saved_grant, current_grant) == False{} : Bool}

law a_presented_handle_works_under_its_original_grant:
  for +grant: Nat
  {may_continue(True{}, grant, grant) == True{} : Bool}
