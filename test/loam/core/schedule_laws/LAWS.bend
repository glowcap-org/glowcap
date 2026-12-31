import Base

# When a store's scheduled collection takes its next step. The model reads
# the same facts the schedule reads, each as the one question it asks.

# What a failed step waits for before it is tried again.
type Wait is Data:
  Nothing{}
  Room{changed: Bool}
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
    case Room{changed}: both(no(committed), no(changed))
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

# Failed writes alone never buy another try. A capacity signal since
# dispatch can wake the collector even before any write can commit.
law a_smallest_step_waits_without_new_room:
  for +refused: Bool
  for +running: Bool
  for +pressed: Bool
  for +orphan: Bool
  for +grown: Bool
  {due(Room{False{}}, False{}, refused, running, pressed, orphan, grown) == False{} : Bool}

law new_room_wakes_a_blocked_cycle:
  for +refused: Bool
  for +pressed: Bool
  for +orphan: Bool
  for +grown: Bool
  {due(Room{True{}}, False{}, refused, True{}, pressed, orphan, grown) == True{} : Bool}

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

# Work is the new positive limit less one. A refused step is twice its
# half plus a bit. Only the smallest step waits for room.
def bit(+odd: Bool) -> Nat:
  match odd:
    case True{}: 1n
    case False{}: 0n

def step(+half: Nat, odd: Bool) -> Nat:
  Nat.add(half, Nat.add(half, bit(odd)))

type Retry is Data:
  Next{step: Nat, wait: Wait}

def refused_for_room(+half: Nat, odd: Bool, work: Nat) -> Retry:
  match half:
    case 0n: Next{1n, Room{False{}}}
    case 1n+rest: Next{1n+Nat.min(work, rest), Nothing{}}

law the_smallest_step_waits_for_room:
  for +odd: Bool
  for +work: Nat
  {refused_for_room(0n, odd, work) == Next{1n, Room{False{}}} : Retry}

# A larger step is tried again at once at a strictly smaller size that is
# never zero, so the halving ends at the smallest step.
law a_larger_step_is_halved_and_tried_at_once:
  for +rest: Nat
  for +odd: Bool
  for +extra: Nat
  {refused_for_room(1n+rest, odd, Nat.add(rest, extra)) == Next{1n+rest, Nothing{}} : Retry}

# The outgoing batch can predate the current work limit. Even if the new
# limit is one, a larger refused batch still has a smaller retry.
law a_handoff_to_one_step_still_retries:
  for +rest: Nat
  for +odd: Bool
  {refused_for_room(1n+rest, odd, 0n) == Next{1n, Nothing{}} : Retry}

def retry_steps(+retry: Retry) -> Nat:
  match retry:
    case Next{count, _}: count

law a_retry_fits_the_new_budget:
  for +half: Nat
  for +odd: Bool
  for +work: Nat
  {Nat.is_le(retry_steps(refused_for_room(half, odd, work)), 1n+work) == True{} : Bool}

law a_halved_step_is_smaller:
  for +rest: Nat
  for +odd: Bool
  {Nat.is_le(1n+1n+rest, step(1n+rest, odd)) == True{} : Bool}

# A near full store that still takes writes. `fruitless` counts the cycles in
# a row that freed nothing, and `since` the events since the last trace began
# that could have left a record unreachable. One less than the events the
# next cycle waits for is `patience`, which doubles with each such cycle.
def patience(fruitless: Nat) -> Nat:
  match fruitless:
    case 0n: 0n
    case 1n+k:
      +p = patience(k)
      1n+Nat.add(p, p)

def near_full_due(fruitless: Nat, since: Nat) -> Bool:
  Nat.is_le(1n+patience(fruitless), since)

# The count after a cycle that freed `reclaimed` records, held to `most`.
def after_cycle(reclaimed: Nat, +fruitless: Nat, most: Nat) -> Nat:
  match reclaimed:
    case 0n: Nat.min(most, 1n+fruitless)
    case 1n+_: 0n

# A write refused for room waits for one event and no more.
def refused_due(since: Nat) -> Bool:
  Nat.is_le(1n, since)

law a_cycle_that_freed_nothing_is_not_followed_at_the_next_event:
  for +fruitless: Nat
  {near_full_due(1n+fruitless, 1n) == False{} : Bool}

law a_cycle_that_freed_a_record_is_followed_at_the_next_event:
  for +reclaimed: Nat
  for +fruitless: Nat
  for +most: Nat
  for +since: Nat
  {near_full_due(after_cycle(1n+reclaimed, fruitless, most), 1n+since) == True{} : Bool}

# A wait without end would satisfy the first law. Every wait ends at its
# count of events.
law every_wait_between_cycles_ends:
  for +fruitless: Nat
  {near_full_due(fruitless, 1n+patience(fruitless)) == True{} : Bool}

law a_refused_write_waits_for_one_event:
  for +since: Nat
  {refused_due(1n+since) == True{} : Bool}

# The wait never passes that of `most` cycles.
law the_count_of_cycles_is_held_to_its_most:
  for +fruitless: Nat
  for +most: Nat
  {Nat.is_le(after_cycle(0n, fruitless, most), most) == True{} : Bool}

# After cycles 1, 2 and 3 that freed nothing the store waits 2, 4 and 8.
law the_wait_doubles:
  {[patience(1n), patience(2n), patience(3n), after_cycle(0n, 3n, 3n), after_cycle(0n, 1n, 3n)] == [1n, 3n, 7n, 3n, 2n] :
    List<&2, Nat>}

# A supplied store can hit the medium's quota even when collection
# still has an allowance. Compare signed headroom without clipping a
# deficit to zero. Inputs are accepted reports after accounting for
# committed records. The ABI bounds the sums before this comparison.
def report(more_allowance: Bool, quota: Nat, used: Nat, next_quota: Nat, next_used: Nat) -> Bool:
  either(more_allowance, Nat.is_lt(Nat.add(quota, next_used), Nat.add(next_quota, used)))

# A one-unit step is parked with a cycle still running and no commit.
def wake(changed: Bool) -> Bool:
  due(Room{changed}, False{}, False{}, True{}, False{}, False{}, False{})

law more_collection_allowance_wakes_even_without_physical_relief:
  for +quota: Nat
  for +used: Nat
  for +next_quota: Nat
  for +next_used: Nat
  {wake(report(True{}, quota, used, next_quota, next_used)) == True{} : Bool}

law at_fixed_quota_only_a_drop_in_use_wakes:
  for +quota: Nat
  for +used: Nat
  for +next: Nat
  {wake(report(False{}, quota, used, quota, next)) == Nat.is_lt(next, used) : Bool}

law at_fixed_use_only_a_rise_in_quota_wakes:
  for +used: Nat
  for +quota: Nat
  for +next: Nat
  {wake(report(False{}, quota, used, next, used)) == Nat.is_lt(quota, next) : Bool}

# Includes equal growth (no wake) even when both reports are over quota.
law growth_must_buy_more_than_the_bytes_written:
  for +quota: Nat
  for +used: Nat
  for +raised: Nat
  for +written: Nat
  {wake(report(False{}, quota, used, Nat.add(raised, quota), Nat.add(written, used))) == Nat.is_lt(written, raised) : Bool}
