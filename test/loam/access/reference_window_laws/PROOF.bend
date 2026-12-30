import Base
import ./LAWS.bend as L

def L.a_window_of_nothing_is_refused(held): {==}

law a_list_inside_its_window_has_no_excess:
  for +count: Nat
  for +spare: Nat
  {L.excess(count, Nat.add(count, spare)) == 0n : Nat}

def a_list_inside_its_window_has_no_excess(count, spare):
  match count:
    case 0n: {==}
    case 1n+more: a_list_inside_its_window_has_no_excess(more, spare)

law the_excess_is_what_is_past_the_window:
  for +keep: Nat
  for +over: Nat
  {L.excess(Nat.add(keep, over), keep) == over : Nat}

def the_excess_is_what_is_past_the_window(keep, over):
  match keep:
    case 0n:
      match over:
        case 0n: {==}
        case 1n+more: {==}
    case 1n+room: the_excess_is_what_is_past_the_window(room, over)

def L.an_append_with_room_drops_nothing(held, spare):
  Equal.cong(Nat, L.Append, n => L.Kept{n}, L.excess(held, Nat.add(held, spare)), 0n,
    a_list_inside_its_window_has_no_excess(held, spare))

def L.an_append_past_the_window_drops_the_excess(room, over):
  Equal.cong(Nat, L.Append, n => L.Kept{n}, L.excess(Nat.add(room, over), room), over,
    the_excess_is_what_is_past_the_window(room, over))

def L.the_survivors_are_the_newest(older, newer):
  match older:
    case Nil{}:
      match newer:
        case Nil{}: {==}
        case field <> rest: {==}
    case field <> rest: L.the_survivors_are_the_newest(rest, newer)
