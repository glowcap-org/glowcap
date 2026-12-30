import Base
import ./LAWS.bend as L

law shrinking_keeps_the_end:
  for +fits: Bool
  for +near: Nat
  for +top: Nat
  for +end: Nat
  {L.shrunk(fits, True{}, near, top, end) == L.Region{True{}, end, end} : L.Region}

def shrinking_keeps_the_end(fits, near, top, end):
  match fits:
    case True{}: {==}
    case False{}: {==}

law one_change_keeps_the_end:
  for +change: L.Change
  for +near: Nat
  for +top: Nat
  for +end: Nat
  {L.laid_out(change, near, L.Region{True{}, top, end}) ==
    L.Region{True{}, L.height(change, end), L.height(change, end)} : L.Region}

def one_change_keeps_the_end(change, near, top, end):
  match change:
    case L.Grow{size}: {==}
    case L.Shrink{+size}:
      shrinking_keeps_the_end(Nat.is_le(top, Nat.sub(end, size)), near, top, Nat.sub(end, size))

law later_changes_keep_the_end:
  for +rest: List<&2, L.Change>
  for +near: Nat
  for +end: Nat
  {L.content(rest, near, L.Region{True{}, end, end}) ==
    L.Region{True{}, L.heights(rest, end), L.heights(rest, end)} : L.Region}

def later_changes_keep_the_end(rest, near, end):
  match rest:
    case Nil{}: {==}
    case +change <> +more:
      Equal.trans(L.Region,
        L.content(more, near, L.laid_out(change, near, L.Region{True{}, end, end})),
        L.content(more, near, L.Region{True{}, L.height(change, end), L.height(change, end)}),
        L.Region{True{}, L.heights(more, L.height(change, end)), L.heights(more, L.height(change, end))},
        Equal.cong(L.Region, L.Region, region => L.content(more, near, region),
          L.laid_out(change, near, L.Region{True{}, end, end}),
          L.Region{True{}, L.height(change, end), L.height(change, end)},
          one_change_keeps_the_end(change, near, end, end)),
        later_changes_keep_the_end(more, near, L.height(change, end)))

def L.any_content_change_leaves_a_reader_at_the_end_on_the_new_end(near, top, end, change, rest):
  Equal.trans(L.Region,
    L.content(rest, near, L.laid_out(change, near, L.Region{True{}, top, end})),
    L.content(rest, near, L.Region{True{}, L.height(change, end), L.height(change, end)}),
    L.Region{True{}, L.heights(rest, L.height(change, end)), L.heights(rest, L.height(change, end))},
    Equal.cong(L.Region, L.Region, region => L.content(rest, near, region),
      L.laid_out(change, near, L.Region{True{}, top, end}),
      L.Region{True{}, L.height(change, end), L.height(change, end)},
      one_change_keeps_the_end(change, near, top, end)),
    later_changes_keep_the_end(rest, near, L.height(change, end)))

law a_smaller_bound_fits:
  for +small: Nat
  for +end: Nat
  for within: {Nat.is_le(1n+small, end) == True{} : Bool}
  {Nat.is_le(small, end) == True{} : Bool}

def a_smaller_bound_fits(small, end, within):
  match small end:
    case 0n 0n: {==}
    case 0n 1n+_: {==}
    case 1n+_ 0n: within
    case 1n+s 1n+e: a_smaller_bound_fits(s, e, within)

law something_is_left_below:
  for +top: Nat
  for +end: Nat
  for within: {Nat.is_le(1n+top, end) == True{} : Bool}
  {L.nothing(Nat.sub(end, top)) == False{} : Bool}

def something_is_left_below(top, end, within):
  match top end:
    case 0n 0n: Equal.sym(Bool, False{}, True{}, within)
    case 0n 1n+_: {==}
    case 1n+_ 0n: Equal.sym(Bool, False{}, True{}, within)
    case 1n+t 1n+e: something_is_left_below(t, e, within)

law going_up_stays_within:
  for +top: Nat
  for +less: Nat
  for +end: Nat
  for within: {Nat.is_le(1n+top, end) == True{} : Bool}
  {Nat.is_le(1n+Nat.sub(top, less), end) == True{} : Bool}

def going_up_stays_within(top, less, end, within):
  match top less:
    case 0n 0n: within
    case 0n 1n+_: within
    case 1n+_ 0n: within
    case 1n+t 1n+l: going_up_stays_within(t, l, end, a_smaller_bound_fits(1n+t, end, within))

def L.any_scroll_up_leaves_the_end(near, was, top, end, less, within):
  Equal.cong(Bool, L.Region, ended => L.Region{ended, Nat.sub(top, less), end},
    L.nothing(Nat.sub(end, Nat.sub(top, less))), False{},
    something_is_left_below(Nat.sub(top, less), end, going_up_stays_within(top, less, end, within)))

law more_below_is_still_below:
  for +end: Nat
  for +size: Nat
  for +top: Nat
  for away: {Nat.is_le(end, top) == False{} : Bool}
  {Nat.is_le(Nat.add(end, size), top) == False{} : Bool}

def more_below_is_still_below(end, size, top, away):
  match end top:
    case 0n 0n: Equal.cong(Bool, Bool, fits => Bool.and(fits, Nat.is_le(size, 0n)), True{}, False{}, away)
    case 0n 1n+t: Equal.cong(Bool, Bool, fits => Bool.and(fits, Nat.is_le(size, 1n+t)), True{}, False{}, away)
    case 1n+_ 0n: {==}
    case 1n+e 1n+t: more_below_is_still_below(e, size, t, away)

def L.content_that_lands_below_a_reader_never_moves_them(sizes, near, top, end, away):
  match sizes:
    case Nil{}: {==}
    case +size <> +rest:
      +lower = Nat.add(end, size)
      +below = more_below_is_still_below(end, size, top, away)
      Equal.trans(L.Region,
        L.grown(rest, near, L.placed(False{}, Nat.is_le(lower, top), top, lower)),
        L.grown(rest, near, L.Region{False{}, top, lower}),
        L.Region{False{}, top, L.total(rest, lower)},
        Equal.cong(Bool, L.Region,
          shown => L.grown(rest, near, L.placed(False{}, shown, top, lower)),
          Nat.is_le(lower, top), False{}, below),
        L.content_that_lands_below_a_reader_never_moves_them(rest, near, top, lower, below))

def L.content_that_shrinks_below_a_reader_never_moves_them(near, top, end, size, fits, away):
  +less = Nat.sub(end, size)
  Equal.trans(L.Region,
    L.shrunk(Nat.is_le(top, less), False{}, near, top, less),
    L.placed(False{}, Nat.is_le(less, top), top, less),
    L.Region{False{}, top, less},
    Equal.cong(Bool, L.Region, fit => L.shrunk(fit, False{}, near, top, less),
      Nat.is_le(top, less), True{}, fits),
    Equal.cong(Bool, L.Region, shown => L.placed(False{}, shown, top, less),
      Nat.is_le(less, top), False{}, away))

def L.a_scroll_down_that_stops_near_the_end_is_kept_there_again(near, was, top, end, far, change, rest, close):
  +now = Nat.add(top, far)
  Equal.trans(L.Region,
    L.content(change <> rest, near, L.Region{Nat.is_le(Nat.sub(end, now), near), Nat.min(now, end), end}),
    L.content(change <> rest, near, L.Region{True{}, Nat.min(now, end), end}),
    L.Region{True{}, L.heights(rest, L.height(change, end)), L.heights(rest, L.height(change, end))},
    Equal.cong(Bool, L.Region,
      ended => L.content(change <> rest, near, L.Region{ended, Nat.min(now, end), end}),
      Nat.is_le(Nat.sub(end, now), near), True{}, close),
    L.any_content_change_leaves_a_reader_at_the_end_on_the_new_end(near, Nat.min(now, end), end, change, rest))

law nothing_is_near:
  for +near: Nat
  {Nat.is_le(0n, near) == True{} : Bool}

def nothing_is_near(near):
  match near:
    case 0n: {==}
    case 1n+_: {==}

def either(flag: Bool, one: Nat, other: Nat) -> Nat:
  match flag:
    case True{}: one
    case False{}: other

law short_of_the_end_is_where_they_stopped:
  for +end: Nat
  for +now: Nat
  for +near: Nat
  for off: {Nat.is_le(Nat.sub(end, now), near) == False{} : Bool}
  {Nat.min(now, end) == now : Nat}

def short_of_the_end_is_where_they_stopped(end, now, near, off):
  match end now:
    case 0n 0n: {==}
    case 0n 1n+n:
      Equal.cong(Bool, Nat, flag => either(flag, 0n, 1n+n), True{}, False{},
        Equal.trans(Bool, True{}, Nat.is_le(0n, near), False{},
          Equal.sym(Bool, Nat.is_le(0n, near), True{}, nothing_is_near(near)), off))
    case 1n+_ 0n: {==}
    case 1n+e 1n+n:
      Equal.cong(Nat, Nat, at => 1n+at, Nat.min(n, e), n,
        short_of_the_end_is_where_they_stopped(e, n, near, off))

def L.a_scroll_down_that_stops_farther_off_goes_on_reading(near, was, top, end, far, off):
  +now = Nat.add(top, far)
  Equal.trans(L.Region,
    L.Region{Nat.is_le(Nat.sub(end, now), near), Nat.min(now, end), end},
    L.Region{Nat.is_le(Nat.sub(end, now), near), now, end},
    L.Region{False{}, now, end},
    Equal.cong(Nat, L.Region, at => L.Region{Nat.is_le(Nat.sub(end, now), near), at, end},
      Nat.min(now, end), now, short_of_the_end_is_where_they_stopped(end, now, near, off)),
    Equal.cong(Bool, L.Region, ended => L.Region{ended, now, end},
      Nat.is_le(Nat.sub(end, now), near), False{}, off))
