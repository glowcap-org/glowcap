import Base

# When a store's scheduled collection takes its next step. The model reads
# the same facts the schedule reads, each as the one question it asks.

# What a failed step waits for before it is tried again.
type Wait is Data:
  Nothing{}
  Commit{}
  Write{}

def either(+a: Bool, b: Bool) -> Bool:
  match a:
    case True{}: True{}
    case False{}: b

def both(+a: Bool, b: Bool) -> Bool:
  match a:
    case True{}: b
    case False{}: False{}

def no(+a: Bool) -> Bool:
  match a:
    case True{}: False{}
    case False{}: True{}

# `committed`: the store committed since the step failed.
# `refused`: a write was refused for room since the step failed.
def held(+wait: Wait, committed: Bool, refused: Bool) -> Bool:
  match wait:
    case Nothing{}: False{}
    case Commit{}: no(committed)
    case Write{}: both(no(committed), no(refused))

# `running`: a cycle is under way.
# `pressed`: the store is near full, or refused a write since the last cycle.
# `orphan`: something since the last trace began could have left a record
# unreachable.
# `grown`: the records grew by the schedule's growth since the last cycle.
def wanted(running: Bool, pressed: Bool, orphan: Bool, grown: Bool) -> Bool:
  either(running, either(both(pressed, orphan), grown))

def unless(+held: Bool, wanted: Bool) -> Bool:
  match held:
    case True{}: False{}
    case False{}: wanted

def due(wait: Wait, committed: Bool, refused: Bool, running: Bool, pressed: Bool, orphan: Bool, grown: Bool) -> Bool:
  unless(held(wait, committed, refused), wanted(running, pressed, orphan, grown))

# A refused smallest step is not tried again until the store commits,
# whatever else is true, so a schedule never spins on a full store.
law a_refused_smallest_step_waits_for_a_commit:
  for +refused: Bool
  for +running: Bool
  for +pressed: Bool
  for +orphan: Bool
  for +grown: Bool
  {due(Commit{}, False{}, refused, running, pressed, orphan, grown) == False{} : Bool}

# A step that failed for another cause waits for a commit or a refused write.
law a_failed_step_waits_for_the_store_to_move:
  for +running: Bool
  for +pressed: Bool
  for +orphan: Bool
  for +grown: Bool
  {due(Write{}, False{}, False{}, running, pressed, orphan, grown) == False{} : Bool}

# A commit ends every wait, so a cycle under way always finishes its steps.
law a_commit_ends_every_wait:
  for +wait: Wait
  for +refused: Bool
  for +pressed: Bool
  for +orphan: Bool
  for +grown: Bool
  {due(wait, True{}, refused, True{}, pressed, orphan, grown) == True{} : Bool}

# A store full of records in use traces once. With no cycle under way, no
# growth and nothing that could have left a record unreachable, no pressure
# and no wait makes a cycle due.
law a_full_store_in_use_does_not_trace_again:
  for +wait: Wait
  for +committed: Bool
  for +refused: Bool
  for +pressed: Bool
  {due(wait, committed, refused, False{}, pressed, False{}, False{}) == False{} : Bool}

# A pressed store with a record that may be unreachable collects, and so
# does a store that grew, when no failed step is waiting.
law pressure_with_a_possible_orphan_is_due:
  for +committed: Bool
  for +refused: Bool
  for +running: Bool
  for +grown: Bool
  {due(Nothing{}, committed, refused, running, True{}, True{}, grown) == True{} : Bool}

law growth_is_due:
  for +committed: Bool
  for +refused: Bool
  for +running: Bool
  for +pressed: Bool
  for +orphan: Bool
  {due(Nothing{}, committed, refused, running, pressed, orphan, True{}) == True{} : Bool}

# A step is twice its half plus a bit. A step refused for room is halved and
# tried at once, and the smallest step waits for a commit.
def bit(+odd: Bool) -> Nat:
  match odd:
    case True{}: 1n
    case False{}: 0n

def step(+half: Nat, odd: Bool) -> Nat:
  Nat.add(half, Nat.add(half, bit(odd)))

type Retry is Data:
  Next{step: Nat, wait: Wait}

def refused_for_room(+half: Nat, odd: Bool) -> Retry:
  match half:
    case 0n: Next{1n, Commit{}}
    case 1n+rest: Next{1n+rest, Nothing{}}

law the_smallest_step_waits_for_a_commit:
  for +odd: Bool
  {refused_for_room(0n, odd) == Next{1n, Commit{}} : Retry}

# A larger step is tried again at once at a strictly smaller size that is
# never zero, so the halving ends at the smallest step.
law a_larger_step_is_halved_and_tried_at_once:
  for +rest: Nat
  for +odd: Bool
  {refused_for_room(1n+rest, odd) == Next{1n+rest, Nothing{}} : Retry}

law a_halved_step_is_smaller:
  for +rest: Nat
  for +odd: Bool
  {Nat.is_le(1n+1n+rest, step(1n+rest, odd)) == True{} : Bool}
