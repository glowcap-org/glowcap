import Base
import ./LAWS.bend as L

def L.first_settlement_wins(later, first):
  match later:
    case Nil{}: {==}
    case next <> rest: L.first_settlement_wins(rest, first)

def reflexive(+stamp: Nat) -> {Nat.is_eq(stamp, stamp) == True{} : Bool}:
  match stamp:
    case 0n: {==}
    case 1n+older: reflexive(older)

def L.retired_stamp_cannot_read_later_row(retired, skipped):
  match retired:
    case 0n: {==}
    case 1n+older: L.retired_stamp_cannot_read_later_row(older, skipped)

def L.settle_live(stamp, detached, decision, live_phase, detached_phase):
  %reflexive(stamp) : {
    L.settle_matching(Nat.is_eq(stamp, stamp), Nat.is_eq(stamp, detached), decision, L.Answers{live_phase, detached_phase}) ==
    L.settle_matching(_, Nat.is_eq(stamp, detached), decision, L.Answers{live_phase, detached_phase}) : L.Answers}
  {==}

def L.settle_detached(retired, skipped, decision, live_phase, detached_phase):
  match retired:
    case 0n: {==}
    case 1n+older: L.settle_detached(older, skipped, decision, live_phase, detached_phase)

def L.an_expired_stamp_cannot_settle_either_incarnation(target, live, detached, decision, current, prior, not_live, not_detached):
  +rows: L.Answers = L.Answers{current, prior}
  %not_live : {
    L.settle_matching(Nat.is_eq(target, live), Nat.is_eq(target, detached), decision, rows) ==
    L.settle_matching(_, False{}, decision, rows) : L.Answers}
  %not_detached : {
    L.settle_matching(Nat.is_eq(target, live), Nat.is_eq(target, detached), decision, rows) ==
    L.settle_matching(Nat.is_eq(target, live), _, decision, rows) : L.Answers}
  {==}

def L.live_redirects_transfer_the_remaining_walk(before, after, start, endpoint, spare):
  match before:
    case Nil{}: {==}
    case stamp <> rest:
      +tail = L.follow(L.matching(rest, after), stamp, endpoint, Nat.add(L.depth(rest), spare))
      +end = L.follow(after, L.last_stamp(rest, stamp), endpoint, spare)
      Equal.trans(L.Walk, L.check_link(Nat.is_eq(stamp, stamp), tail), tail, end,
        Equal.cong(Bool, L.Walk, ok => L.check_link(ok, tail), Nat.is_eq(stamp, stamp), True{},
          reflexive(stamp)),
        L.live_redirects_transfer_the_remaining_walk(rest, after, stamp, endpoint, spare))

def L.a_live_route_reaches_its_exact_endpoint(route, start, endpoint, spare):
  L.live_redirects_transfer_the_remaining_walk(route, Nil{}, start, endpoint, spare)

def L.a_missing_or_reused_target_blocks_every_suffix(before, loss, after, start, endpoint, spare):
  match loss:
    case L.Missing{}:
      L.live_redirects_transfer_the_remaining_walk(before, L.Gone{} <> after, start, endpoint, 1n+spare)
    case L.Reused{old, gap}:
      +new = L.successor(old, gap)
      +links: List<&2, L.Lookup> = L.Found{old, new} <> after
      +tail = L.follow(after, new, endpoint, spare)
      Equal.trans(L.Walk, L.follow(L.matching(before, links), start, endpoint, Nat.add(L.depth(before), 1n+spare)),
        L.check_link(Nat.is_eq(old, new), tail), L.Released{},
        L.live_redirects_transfer_the_remaining_walk(before, links, start, endpoint, 1n+spare),
        Equal.cong(Bool, L.Walk, ok => L.check_link(ok, tail), Nat.is_eq(old, new), False{},
          L.retired_stamp_cannot_read_later_row(old, gap)))

def L.an_exhausted_budget_prevents_any_further_redirect(before, next, after, start, endpoint):
  match next:
    case L.Gone{}:
      L.live_redirects_transfer_the_remaining_walk(before, L.Gone{} <> after, start, endpoint, 0n)
    case L.Found{wanted, seen}:
      L.live_redirects_transfer_the_remaining_walk(before, L.Found{wanted, seen} <> after, start, endpoint, 0n)

def L.outside_ownership_keeps_one_visit_regardless_of_incoming_edges(before, after):
  {==}

def L.an_indirect_projection_is_visited_once_exactly_when_reached(before, after):
  match before after:
    case 0n 0n: {==}
    case 0n 1n+_: {==}
    case 1n+_ _: {==}
