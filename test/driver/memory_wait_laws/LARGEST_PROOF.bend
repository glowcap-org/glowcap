import Base
import ./LARGEST.bend as L
import ../../support/bounded_arithmetic/PROOF.bend as Arithmetic

def L.only_the_hosts_own_work_can_spare_a_session(replies, started, parked):
  match replies:
    case 0n: {==}
    case 1n+n: L.only_the_hosts_own_work_can_spare_a_session(n, started, parked)

def L.a_parked_call_is_not_quiet(replies, started):
  match replies started:
    case 0n 0n: {==}
    case 0n 1n+_: {==}
    case 1n+_ _: {==}

law lift:
  for +larger: Bool
  for +a: Nat
  for +b: Nat
  for +x: Bool
  for +y: Bool
  {L.bytes(L.select(larger, L.Holding{1n+a, x}, L.Holding{1n+b, y})) ==
    1n+L.bytes(L.select(larger, L.Holding{a, x}, L.Holding{b, y})) : Nat}

def lift(larger, a, b, x, y):
  match larger:
    case True{}: {==}
    case False{}: {==}

def L.one_more_session_preserves_the_maximum(a, b, x, y):
  match a b:
    case 0n 0n: {==}
    case 0n 1n+_: {==}
    case 1n+_ 0n: {==}
    case 1n+i 1n+j:
      Equal.trans(Nat, L.bytes(L.select(Nat.is_lt(i, j), L.Holding{1n+i, x}, L.Holding{1n+j, y})),
        1n+L.bytes(L.consider(L.Holding{i, x}, L.Holding{j, y})), 1n+Nat.max(i, j),
        lift(Nat.is_lt(i, j), i, j, x, y),
        Equal.cong(Nat, Nat, n => 1n+n, L.bytes(L.consider(L.Holding{i, x}, L.Holding{j, y})), Nat.max(i, j),
          L.one_more_session_preserves_the_maximum(i, j, x, y)))

def L.every_scan_keeps_the_maximum_including_closing_rows(rest, leader):
  match rest leader:
    case Nil{} _: {==}
    case L.Holding{b, y} <> +rows L.Holding{a, x}:
      +next = L.consider(L.Holding{a, x}, L.Holding{b, y})
      %L.one_more_session_preserves_the_maximum(a, b, x, y) : {
        L.bytes(L.scan(rows, next)) == L.maximum(rows, _) : Nat}
      L.every_scan_keeps_the_maximum_including_closing_rows(rows, next)

def L.pruning_a_quiet_candidate_cannot_change_its_final_eligibility(gap, limit, growth):
  match gap limit:
    case 0n 0n:
      match growth:
        case 0n: {==}
        case 1n+_: {==}
    case 0n 1n+_: {==}
    case 1n+_ 0n: {==}
    case 1n+i 1n+j: L.pruning_a_quiet_candidate_cannot_change_its_final_eligibility(i, j, growth)

law no_greater_than_self:
  for +a: Nat
  {Nat.is_lt(a, a) == False{} : Bool}

def no_greater_than_self(a):
  match a:
    case 0n: {==}
    case 1n+i: no_greater_than_self(i)

def L.a_tie_keeps_the_first_session(a, x, y):
  %no_greater_than_self(a) : {L.select(Nat.is_lt(a, a), L.Holding{a, x}, L.Holding{a, y}) == L.select(_, L.Holding{a, x}, L.Holding{a, y}) : L.Candidate}
  {==}

def L.a_previous_ending_waits_for_release(winner): {==}

def L.only_a_live_winner_is_ended(amount, live): {==}

def L.only_the_original_prefix_can_remain(trace, old):
  match trace old:
    case Nil{} 0n: {==}
    case Nil{} 1n+_: {==}
    case L.Append{_} <> rest n: L.only_the_original_prefix_can_remain(rest, n)
    case L.Take{size} <> rest n:
      %Arithmetic.subtract_two(n, size, L.taken(rest)) : {L.left(rest, Nat.sub(n, size)) == _ : Nat}
      L.only_the_original_prefix_can_remain(rest, Nat.sub(n, size))

def L.a_blocked_write_cannot_regain_weight(trace):
  L.only_the_original_prefix_can_remain(trace, 0n)

def L.the_prefix_must_cover_the_refusal_and_exceed_the_gap(held, gap, old, need):
  match held:
    case 0n: {==}
    case 1n+h: L.the_prefix_must_cover_the_refusal_and_exceed_the_gap(h, gap, old, need)

law gap_at_least_the_prefix:
  for +old: Nat
  for +other: Nat
  for +extra: Nat
  {Nat.is_lt(Nat.add(Nat.add(old, other), extra), old) == False{} : Bool}

def gap_at_least_the_prefix(old, other, extra):
  match old other extra:
    case 0n 0n 0n: {==}
    case 0n 0n 1n+_: {==}
    case 0n 1n+_ _: {==}
    case 1n+n a b: gap_at_least_the_prefix(n, a, b)

law never_both:
  for +enough: Bool
  {Bool.and(enough, False{}) == False{} : Bool}

def never_both(enough):
  match enough:
    case True{}: {==}
    case False{}: {==}

def L.half_the_largest_or_less_never_wins(old, other, extra, need):
  +held = Nat.add(old, other)
  +gap = Nat.add(held, extra)
  +enough = Nat.is_le(need, old)
  Equal.trans(Bool, L.beats(held, gap, old, need), Bool.and(enough, Nat.is_lt(gap, old)), False{},
    L.the_prefix_must_cover_the_refusal_and_exceed_the_gap(held, gap, old, need),
    Equal.trans(Bool, Bool.and(enough, Nat.is_lt(gap, old)), Bool.and(enough, False{}), False{},
      Equal.cong(Bool, Bool, b => Bool.and(enough, b), Nat.is_lt(gap, old), False{},
        gap_at_least_the_prefix(old, other, extra)), never_both(enough)))

def L.checking_the_floor_in_parts_preserves_admission(first, rest, floor):
  match first floor:
    case 0n 0n: {==}
    case 0n 1n+_: {==}
    case 1n+_ 0n: {==}
    case 1n+i 1n+n: L.checking_the_floor_in_parts_preserves_admission(i, rest, n)

law reserve_after_subtraction:
  for +held: Nat
  for +need: Nat
  for +extra: Nat
  {Nat.is_le(1n+extra, Nat.sub(held, need)) == Nat.is_le(Nat.add(need, 1n+extra), held) : Bool}

def reserve_after_subtraction(held, need, extra):
  match held need:
    case 0n 0n: {==}
    case 0n 1n+_: {==}
    case 1n+_ 0n: {==}
    case 1n+h 1n+n: reserve_after_subtraction(h, n, extra)

def L.quiet_relief_pays_for_the_shortage_and_reserve(held, gap, need, extra):
  Equal.cong(Bool, Bool, b => Bool.and(Nat.is_lt(gap, need), b),
    Nat.is_le(1n+extra, Nat.sub(held, need)), Nat.is_le(Nat.add(need, 1n+extra), held),
    reserve_after_subtraction(held, need, extra))

def L.a_quiet_session_at_half_or_less_never_wins(held, more, need, extra):
  match held need:
    case 0n 0n: never_both(Nat.is_lt(more, 0n))
    case 0n 1n+n: never_both(Nat.is_lt(more, 1n+n))
    case 1n+_ 0n: {==}
    case 1n+h 1n+n: L.a_quiet_session_at_half_or_less_never_wins(h, more, n, extra)

def no_drop(b: Bool) -> {False{} == Bool.and(b, False{}) : Bool}:
  match b:
    case True{}: {==}
    case False{}: {==}

def below_both(gap: Nat, a: Nat, b: Nat) ->
    {Nat.is_lt(gap, Nat.min(a, b)) == Bool.and(Nat.is_lt(gap, a), Nat.is_lt(gap, b)) : Bool}:
  match gap a b:
    case 0n 0n 0n: {==}
    case 0n 0n 1n+_: {==}
    case 0n 1n+_ 0n: {==}
    case 0n 1n+_ 1n+_: {==}
    case 1n+_ 0n _: {==}
    case 1n+g 1n+x 0n: no_drop(Nat.is_lt(g, x))
    case 1n+g 1n+x 1n+y: below_both(g, x, y)

def L.a_smaller_close_preserves_a_net_drop(start, now, need, gap):
  match start now:
    case 1n+s 1n+n: L.a_smaller_close_preserves_a_net_drop(s, n, need, gap)
    case 0n 1n+_:
      match need gap:
        case 0n 0n: {==}
        case 0n 1n+_: {==}
        case 1n+_ 0n: {==}
        case 1n+a 1n+b: no_drop(Nat.is_lt(b, a))
    case 0n 0n: below_both(gap, need, 0n)
    case 1n+s 0n: below_both(gap, need, 1n+s)

def L.continued_refusal_keeps_the_largest(times):
  match times:
    case Nil{}: {==}
    case _ <> rest: L.continued_refusal_keeps_the_largest(rest)

def L.no_reading_before_release_buys_relief(refusing, elapsed): {==}

def L.a_quick_return_after_relief_requires_a_net_drop(times, elapsed):
  match times:
    case Nil{}: {==}
    case _ <> rest: L.a_quick_return_after_relief_requires_a_net_drop(rest, elapsed)

def L.a_full_clear_interval_restores_both_preferences(refusing, elapsed):
  match refusing:
    case True{}: {==}
    case False{}: {==}

def L.a_closing_maximum_cannot_be_bypassed(recovery, hard, weighted, eligible, owes, own):
  match recovery:
    case L.Fresh{}: {==}
    case L.ClosingSession{}: {==}
    case L.Unrelieved{}: {==}
    case L.ClearSince{}: {==}
    case L.Returning{}: {==}

def L.hard_pressure_disables_both_preferences(weighted, eligible, owes, own): {==}

def L.old_output_precedes_protecting_a_call(eligible, owes, own): {==}

def L.a_finalist_owing_output_cannot_spare_the_maximum(eligible, own):
  match eligible:
    case True{}: {==}
    case False{}: {==}

def L.a_quiet_alternative_requires_host_work(replies, started, parked):
  match replies started:
    case 0n 0n: {==}
    case 0n 1n+_: {==}
    case 1n+n _: L.a_quiet_alternative_requires_host_work(n, started, parked)

def L.a_release_without_relief_disables_both_preferences(times, hard, weighted, eligible, owes, own):
  match times hard:
    case Nil{} True{}: {==}
    case Nil{} False{}: {==}
    case _ <> rest _: L.a_release_without_relief_disables_both_preferences(rest, hard, weighted, eligible, owes, own)

def L.a_quick_return_ignores_weight_and_rechecks_owed_output(weighted, eligible, owes, own):
  match weighted:
    case True{}: {==}
    case False{}: {==}
