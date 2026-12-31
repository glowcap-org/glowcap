import Base
import ./LAWS.bend as L
import ./HOLDER_PROOF.bend as Holder
import ../../../foundation/pressure/heap_laws/ORDER.bend as O

def L.a_smallest_step_waits_without_new_room(refused, running, pressed, orphan, grown): {==}

def L.new_room_wakes_a_blocked_cycle(refused, pressed, orphan, grown): {==}

def L.a_failed_step_waits_for_the_store_to_move(running, pressed, orphan, grown): {==}

def L.a_commit_ends_every_wait(wait, refused, pressed, orphan, grown):
  match wait:
    case L.Nothing{}: {==}
    case L.Room{_}: {==}
    case L.Write{}: {==}

law no_trace:
  for +committed: Bool
  for +changed: Bool
  for +pressed: Bool
  {L.due(L.Write{}, committed, changed, False{}, pressed, False{}, False{}) == False{} : Bool}

def no_trace(committed, changed, pressed):
  match committed:
    case True{}:
      match pressed:
        case True{}: {==}
        case False{}: {==}
    case False{}:
      match changed:
        case True{}:
          match pressed:
            case True{}: {==}
            case False{}: {==}
        case False{}: {==}

def L.a_full_store_in_use_does_not_trace_again(wait, committed, refused, pressed):
  match wait:
    case L.Nothing{}:
      match pressed:
        case True{}: {==}
        case False{}: {==}
    case L.Room{changed}: no_trace(committed, changed, pressed)
    case L.Write{}: no_trace(committed, refused, pressed)

def L.pressure_with_a_possible_orphan_is_due(committed, refused, running, grown):
  match running:
    case True{}: {==}
    case False{}: {==}

def L.growth_is_due(committed, refused, running, pressed, orphan):
  match running:
    case True{}: {==}
    case False{}:
      match pressed:
        case True{}:
          match orphan:
            case True{}: {==}
            case False{}: {==}
        case False{}: {==}

def L.the_smallest_step_waits_for_room(odd, work): {==}

law room_for_the_half:
  for +half: Nat
  for +extra: Nat
  {Nat.min(Nat.add(half, extra), half) == half : Nat}

def room_for_the_half(half, extra):
  match half:
    case 0n:
      match extra:
        case 0n: {==}
        case 1n+_: {==}
    case 1n+n:
      %room_for_the_half(n, extra) : {1n+Nat.min(Nat.add(n, extra), n) == 1n+_ : Nat}
      {==}

def L.a_larger_step_is_halved_and_tried_at_once(rest, odd, extra):
  Equal.cong(Nat, L.Retry, n => L.Next{1n+n, L.Nothing{}}, Nat.min(Nat.add(rest, extra), rest), rest,
    room_for_the_half(rest, extra))

law zero_is_a_lower_bound:
  for +n: Nat
  {Nat.is_le(0n, n) == True{} : Bool}

def zero_is_a_lower_bound(n):
  match n:
    case 0n: {==}
    case 1n+rest: {==}

law a_number_is_below_itself_and_more:
  for +n: Nat
  for +more: Nat
  {Nat.is_le(1n+n, Nat.add(n, 1n+more)) == True{} : Bool}

def a_number_is_below_itself_and_more(n, more):
  match n:
    case 0n: zero_is_a_lower_bound(more)
    case 1n+rest: a_number_is_below_itself_and_more(rest, more)

def L.a_halved_step_is_smaller(rest, odd):
  a_number_is_below_itself_and_more(rest, Nat.add(rest, L.bit(odd)))

def L.a_cycle_that_freed_nothing_is_not_followed_at_the_next_event(fruitless): {==}

def L.a_cycle_that_freed_a_record_is_followed_at_the_next_event(reclaimed, fruitless, most, since):
  match since:
    case 0n: {==}
    case 1n+s: {==}

law at_most_itself:
  for +n: Nat
  {Nat.is_le(n, n) == True{} : Bool}

def at_most_itself(n):
  match n:
    case 0n: {==}
    case 1n+m: at_most_itself(m)

def L.every_wait_between_cycles_ends(fruitless): at_most_itself(L.patience(fruitless))

def L.a_refused_write_waits_for_one_event(since):
  match since:
    case 0n: {==}
    case 1n+s: {==}

law the_lesser_is_at_most_the_first:
  for +a: Nat
  for +b: Nat
  {Nat.is_le(Nat.min(a, b), a) == True{} : Bool}

def the_lesser_is_at_most_the_first(a, b):
  match a b:
    case 0n _: {==}
    case 1n+x 0n: {==}
    case 1n+x 1n+y: the_lesser_is_at_most_the_first(x, y)

def L.the_count_of_cycles_is_held_to_its_most(fruitless, most): the_lesser_is_at_most_the_first(most, 1n+fruitless)

def L.the_wait_doubles(): {==}

def L.a_handoff_to_one_step_still_retries(rest, odd): {==}

def L.a_retry_fits_the_new_budget(half, odd, work):
  match half:
    case 0n: zero_is_a_lower_bound(work)
    case 1n+rest: the_lesser_is_at_most_the_first(work, rest)

def L.more_collection_allowance_wakes_even_without_physical_relief(quota, used, next_quota, next_used): {==}

def wakes(+changed: Bool) -> {L.wake(changed) == changed : Bool}:
  match changed:
    case True{}: {==}
    case False{}: {==}

def L.at_fixed_quota_only_a_drop_in_use_wakes(quota, used, next):
  match quota:
    case 0n: wakes(Nat.is_lt(next, used))
    case 1n+n: L.at_fixed_quota_only_a_drop_in_use_wakes(n, used, next)

def L.at_fixed_use_only_a_rise_in_quota_wakes(used, quota, next):
  %O.sum_commutes(used, quota) : {L.wake(Nat.is_lt(_, Nat.add(next, used))) == Nat.is_lt(quota, next) : Bool}
  %O.sum_commutes(used, next) : {L.wake(Nat.is_lt(Nat.add(used, quota), _)) == Nat.is_lt(quota, next) : Bool}
  L.at_fixed_quota_only_a_drop_in_use_wakes(used, next, quota)

def L.growth_must_buy_more_than_the_bytes_written(quota, used, raised, written):
  %O.sum_swaps(written, quota, used) : {
    L.wake(Nat.is_lt(_, Nat.add(Nat.add(raised, quota), used))) == Nat.is_lt(written, raised) : Bool}
  %Equal.sym(Nat, Nat.add(Nat.add(raised, quota), used), Nat.add(raised, Nat.add(quota, used)), O.sum_associates(raised, quota, used)) : {
    L.wake(Nat.is_lt(Nat.add(written, Nat.add(quota, used)), _)) == Nat.is_lt(written, raised) : Bool}
  L.at_fixed_use_only_a_rise_in_quota_wakes(Nat.add(quota, used), written, raised)
