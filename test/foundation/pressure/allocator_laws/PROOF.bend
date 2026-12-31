import Base
import ./LAWS.bend as L
import ../heap_laws/ORDER.bend as O

def pulled_cost(+table: List<&2, List<&2, Nat>>, pulled: L.Pulled, was: Nat) -> Nat:
  match pulled:
    case L.Absent{}: was
    case L.Pulled{block, rest}: Nat.add(L.cost(table, block), L.costs(table, rest))

law passing_one_keeps_the_cost:
  for +table: List<&2, List<&2, Nat>>
  for +first: L.Block
  for +pulled: L.Pulled
  for +was: Nat
  for +same: {pulled_cost(table, pulled, was) == was : Nat}
  {pulled_cost(table, L.past(first, pulled), Nat.add(L.cost(table, first), was)) == Nat.add(L.cost(table, first), was) :
    Nat}

def passing_one_keeps_the_cost(table, first, pulled, was, same):
  match pulled:
    case L.Absent{}: {==}
    case L.Pulled{+block, +rest}:
      +one = L.cost(table, first)
      +two = L.cost(table, block)
      +others = L.costs(table, rest)
      Equal.trans(Nat, Nat.add(two, Nat.add(one, others)), Nat.add(one, Nat.add(two, others)), Nat.add(one, was),
        O.sum_swaps(two, one, others),
        Equal.cong(Nat, Nat, x => Nat.add(one, x), Nat.add(two, others), was, same))

law pulling_keeps_the_cost:
  for +live: List<&2, L.Block>
  for +at: Nat
  for +table: List<&2, List<&2, Nat>>
  {pulled_cost(table, L.pull(live, at), L.costs(table, live)) == L.costs(table, live) : Nat}

def pulling_keeps_the_cost(live, at, table):
  match live at:
    case Nil{} _: {==}
    case _ <> _ 0n: {==}
    case +first <> +rest 1n+n:
      passing_one_keeps_the_cost(table, first, L.pull(rest, n), L.costs(table, rest), pulling_keeps_the_cost(rest, n, table))

law giving_back_a_part_leaves_the_rest:
  for +part: Nat
  for +rest: Nat
  for +bytes: Nat
  for +live: List<&2, L.Block>
  for +sum: {bytes == Nat.add(part, rest) : Nat}
  {L.give_back(part, bytes, live) == L.Count{rest, live} : L.Ledger}

def giving_back_a_part_leaves_the_rest(part, rest, bytes, live, sum):
  +all = Nat.add(part, rest)
  Equal.trans(L.Ledger, L.give_back(part, bytes, live), L.give_back(part, all, live), L.Count{rest, live},
    Equal.cong(Nat, L.Ledger, x => L.give_back(part, x, live), bytes, all, sum),
    Equal.trans(L.Ledger, L.less(Nat.is_le(part, all), part, all, live), L.Count{Nat.sub(all, part), live},
      L.Count{rest, live},
      Equal.cong(Bool, L.Ledger, x => L.less(x, part, all, live), Nat.is_le(part, all), True{},
        O.more_is_more(part, rest)),
      Equal.cong(Nat, L.Ledger, x => L.Count{x, live}, Nat.sub(all, part), rest,
        O.taking_back_what_was_added(part, rest))))

law one_way_or_the_other:
  for +a: Nat
  for +b: Nat
  for +not_less: {Nat.is_le(a, b) == False{} : Bool}
  {Nat.is_le(b, a) == True{} : Bool}

def one_way_or_the_other(a, b, not_less):
  match a b:
    case 0n +b:
      O.not_both(Nat.is_le(b, 0n), True{},
        Equal.trans(Bool, False{}, Nat.is_le(0n, b), True{}, Equal.sym(Bool, Nat.is_le(0n, b), False{}, not_less),
          O.least(b)))
    case 1n+_ 0n: {==}
    case 1n+x 1n+y: one_way_or_the_other(x, y, not_less)

# A size is what it has over a smaller one, and the smaller one.
law over_and_under:
  for +large: Nat
  for +small: Nat
  for +rest: Nat
  for +fits: {Nat.is_le(small, large) == True{} : Bool}
  {Nat.add(large, rest) == Nat.add(Nat.sub(large, small), Nat.add(small, rest)) : Nat}

def over_and_under(large, small, rest, fits):
  +over = Nat.sub(large, small)
  Equal.trans(Nat, Nat.add(large, rest), Nat.add(Nat.add(over, small), rest), Nat.add(over, Nat.add(small, rest)),
    Equal.cong(Nat, Nat, x => Nat.add(x, rest), large, Nat.add(over, small),
      Equal.sym(Nat, Nat.add(over, small), large, O.room_and_part(small, large, fits))),
    O.sum_associates(over, small, rest))

law recharging_swaps_one_cost_for_another:
  for +shrinks: Bool
  for +old: Nat
  for +new: Nat
  for +rest: Nat
  for +bytes: Nat
  for +live: List<&2, L.Block>
  for +which: {Nat.is_le(new, old) == shrinks : Bool}
  for +sum: {bytes == Nat.add(old, rest) : Nat}
  {L.recharge(shrinks, old, new, bytes, live) == L.Count{Nat.add(new, rest), live} : L.Ledger}

def recharging_swaps_one_cost_for_another(shrinks, old, new, rest, bytes, live, which, sum):
  match shrinks:
    case True{}:
      giving_back_a_part_leaves_the_rest(Nat.sub(old, new), Nat.add(new, rest), bytes, live,
        Equal.trans(Nat, bytes, Nat.add(old, rest), Nat.add(Nat.sub(old, new), Nat.add(new, rest)), sum,
          over_and_under(old, new, rest, which)))
    case False{}:
      +more = Nat.sub(new, old)
      Equal.cong(Nat, L.Ledger, x => L.Count{x, live}, Nat.add(bytes, more), Nat.add(new, rest),
        Equal.trans(Nat, Nat.add(bytes, more), Nat.add(more, bytes), Nat.add(new, rest), O.sum_commutes(bytes, more),
          Equal.trans(Nat, Nat.add(more, bytes), Nat.add(more, Nat.add(old, rest)), Nat.add(new, rest),
            Equal.cong(Nat, Nat, x => Nat.add(more, x), bytes, Nat.add(old, rest), sum),
            Equal.sym(Nat, Nat.add(new, rest), Nat.add(more, Nat.add(old, rest)),
              over_and_under(new, old, rest, one_way_or_the_other(new, old, which))))))

def counted(+table: List<&2, List<&2, Nat>>, +live: List<&2, L.Block>) -> L.Ledger:
  L.Count{L.costs(table, live), live}

law resizing_is_counted:
  for +table: List<&2, List<&2, Nat>>
  for +pulled: L.Pulled
  for +len: Nat
  for +live: List<&2, L.Block>
  for +same: {pulled_cost(table, pulled, L.costs(table, live)) == L.costs(table, live) : Nat}
  {L.resize_pulled(table, pulled, len, L.costs(table, live), live) == counted(table, L.resized(pulled, len, live)) :
    L.Ledger}

def resizing_is_counted(table, pulled, len, live, same):
  match pulled:
    case L.Absent{}: {==}
    case L.Pulled{L.Block{+was, +alignment}, +rest}:
      +old = L.cost_at(table, was, alignment)
      +new = L.cost_at(table, len, alignment)
      recharging_swaps_one_cost_for_another(Nat.is_le(new, old), old, new, L.costs(table, rest), L.costs(table, live),
        L.Block{len, alignment} <> rest, {==},
        Equal.sym(Nat, Nat.add(old, L.costs(table, rest)), L.costs(table, live), same))

law freeing_is_counted:
  for +table: List<&2, List<&2, Nat>>
  for +pulled: L.Pulled
  for +live: List<&2, L.Block>
  for +same: {pulled_cost(table, pulled, L.costs(table, live)) == L.costs(table, live) : Nat}
  {L.free_pulled(table, pulled, L.costs(table, live), live) == counted(table, L.freed(pulled, live)) : L.Ledger}

def freeing_is_counted(table, pulled, live, same):
  match pulled:
    case L.Absent{}: {==}
    case L.Pulled{+block, +rest}:
      giving_back_a_part_leaves_the_rest(L.cost(table, block), L.costs(table, rest), L.costs(table, live), rest,
        Equal.sym(Nat, Nat.add(L.cost(table, block), L.costs(table, rest)), L.costs(table, live), same))

law a_change_is_counted:
  for +table: List<&2, List<&2, Nat>>
  for +change: L.Change
  for +live: List<&2, L.Block>
  {L.charge(table, change, counted(table, live)) == counted(table, L.change_live(change, live)) : L.Ledger}

def a_change_is_counted(table, change, live):
  match change:
    case L.Allocate{+len, +alignment}:
      +new = L.cost_at(table, len, alignment)
      Equal.cong(Nat, L.Ledger, x => L.Count{x, L.Block{len, alignment} <> live}, Nat.add(L.costs(table, live), new),
        Nat.add(new, L.costs(table, live)), O.sum_commutes(L.costs(table, live), new))
    case L.Resize{+at, +len}:
      resizing_is_counted(table, L.pull(live, at), len, live, pulling_keeps_the_cost(live, at, table))
    case L.Free{+at}: freeing_is_counted(table, L.pull(live, at), live, pulling_keeps_the_cost(live, at, table))

law a_history_is_counted:
  for +table: List<&2, List<&2, Nat>>
  for +changes: List<&2, L.Change>
  for +live: List<&2, L.Block>
  {L.charge_all(table, changes, counted(table, live)) == counted(table, L.live_after(changes, live)) : L.Ledger}

def a_history_is_counted(table, changes, live):
  match changes:
    case Nil{}: {==}
    case +change <> +rest:
      +next = L.change_live(change, live)
      Equal.trans(L.Ledger, L.charge_all(table, rest, L.charge(table, change, counted(table, live))),
        L.charge_all(table, rest, counted(table, next)), counted(table, L.live_after(rest, next)),
        Equal.cong(L.Ledger, L.Ledger, x => L.charge_all(table, rest, x), L.charge(table, change, counted(table, live)),
          counted(table, next), a_change_is_counted(table, change, live)),
        a_history_is_counted(table, rest, next))

def L.the_count_is_what_the_live_blocks_cost(table, changes):
  a_history_is_counted(table, changes, Nil{})

def L.freeing_every_block_returns_the_count_to_zero(table, changes, none):
  Equal.trans(L.Ledger, L.charge_all(table, changes, L.Count{0n, Nil{}}), counted(table, L.live_after(changes, Nil{})),
    L.Count{0n, Nil{}}, a_history_is_counted(table, changes, Nil{}),
    Equal.cong(List<&2, L.Block>, L.Ledger, x => counted(table, x), L.live_after(changes, Nil{}), Nil{}, none))

law an_equal_recharge_changes_nothing:
  for +shrinks: Bool
  for +each: Nat
  for +bytes: Nat
  for +live: List<&2, L.Block>
  {L.recharge(shrinks, each, each, bytes, live) == L.Count{bytes, live} : L.Ledger}

law nothing_over_itself:
  for +a: Nat
  {Nat.sub(a, a) == 0n : Nat}

def nothing_over_itself(a):
  match a:
    case 0n: {==}
    case 1n+n: nothing_over_itself(n)

def an_equal_recharge_changes_nothing(shrinks, each, bytes, live):
  match shrinks:
    case True{}:
      giving_back_a_part_leaves_the_rest(Nat.sub(each, each), bytes, bytes, live,
        Equal.cong(Nat, Nat, x => Nat.add(x, bytes), 0n, Nat.sub(each, each),
          Equal.sym(Nat, Nat.sub(each, each), 0n, nothing_over_itself(each))))
    case False{}:
      Equal.cong(Nat, L.Ledger, x => L.Count{x, live}, Nat.add(bytes, Nat.sub(each, each)), bytes,
        Equal.trans(Nat, Nat.add(bytes, Nat.sub(each, each)), Nat.add(bytes, 0n), bytes,
          Equal.cong(Nat, Nat, x => Nat.add(bytes, x), Nat.sub(each, each), 0n, nothing_over_itself(each)),
          O.nothing_more(bytes)))

def L.a_resize_of_equal_cost_leaves_the_count(table, live, at, was, alignment, rest, len, bytes, there, equal):
  +old = L.cost_at(table, was, alignment)
  +new = L.cost_at(table, len, alignment)
  +after : List<&2, L.Block> = L.Block{len, alignment} <> rest
  Equal.trans(L.Ledger, L.resize_pulled(table, L.pull(live, at), len, bytes, live),
    L.recharge(Nat.is_le(new, old), old, new, bytes, after), L.Count{bytes, after},
    Equal.cong(L.Pulled, L.Ledger, x => L.resize_pulled(table, x, len, bytes, live), L.pull(live, at),
      L.Pulled{L.Block{was, alignment}, rest}, there),
    Equal.trans(L.Ledger, L.recharge(Nat.is_le(new, old), old, new, bytes, after),
      L.recharge(Nat.is_le(old, old), old, old, bytes, after), L.Count{bytes, after},
      Equal.cong(Nat, L.Ledger, x => L.recharge(Nat.is_le(x, old), old, x, bytes, after), new, old, equal),
      an_equal_recharge_changes_nothing(Nat.is_le(old, old), old, bytes, after)))

def L.a_history_of_resizes_comes_back_to_zero(): {==}

law either_way_true:
  for +a: Bool
  {Bool.or(a, True{}) == True{} : Bool}

def either_way_true(a):
  match a:
    case True{}: {==}
    case False{}: {==}

law a_wait_refuses_new_work:
  for +bytes: Nat
  for +memory: L.Memory
  for +waits: {Nat.is_le(1n+bytes, L.unmet(memory)) == True{} : Bool}
  {L.refuses_new(memory) == True{} : Bool}

def a_wait_refuses_new_work(bytes, memory, waits):
  match memory:
    case L.Memory{+soft, _, _, +count, +above, 0n, _}:
      O.not_both(Bool.or(Nat.is_le(soft, Nat.add(count, above)), False{}), True{}, waits)
    case L.Memory{+soft, _, _, +count, +above, 1n+_, _}: either_way_true(Nat.is_le(soft, Nat.add(count, above)))

law a_made_allocation_keeps_a_larger_wait:
  for +enough: Bool
  for +was: Nat
  for +asked: Nat
  for +bytes: Nat
  for +which: {Nat.is_le(was, asked) == enough : Bool}
  for +waits: {Nat.is_le(1n+bytes, was) == True{} : Bool}
  for +goes_on: {Bool.not(Nat.is_le(1n+bytes, asked)) == True{} : Bool}
  {Nat.is_le(1n+bytes, L.after_made(enough, was)) == True{} : Bool}

def a_made_allocation_keeps_a_larger_wait(enough, was, asked, bytes, which, waits, goes_on):
  match enough:
    case False{}: waits
    case True{}:
      Equal.trans(Bool, False{}, Bool.not(Nat.is_le(1n+bytes, asked)), True{},
        Equal.sym(Bool, Bool.not(Nat.is_le(1n+bytes, asked)), False{},
          Equal.cong(Bool, Bool, x => Bool.not(x), Nat.is_le(1n+bytes, asked), True{},
            O.onward(1n+bytes, was, asked, waits, which))),
        goes_on)

law a_refused_allocation_keeps_a_wait:
  for +on: Bool
  for +bytes: Nat
  for +asked: Nat
  for +was: Nat
  for +waits: {Nat.is_le(1n+bytes, was) == True{} : Bool}
  {Nat.is_le(1n+bytes, L.after_refused(on, asked, was)) == True{} : Bool}

def a_refused_allocation_keeps_a_wait(on, bytes, asked, was, waits):
  match on:
    case True{}: waits
    case False{}:
      O.onward(1n+bytes, was, Nat.max(asked, was), waits, O.second_is_no_more_than_the_larger(asked, was))

law allocating_keeps_a_wait:
  for +is_made: Bool
  for +asked: Nat
  for +now: Nat
  for +memory: L.Memory
  for +bytes: Nat
  for +waits: {Nat.is_le(1n+bytes, L.unmet(memory)) == True{} : Bool}
  for +goes_on: {Bool.not(Bool.and(is_made, Nat.is_le(1n+bytes, asked))) == True{} : Bool}
  {Nat.is_le(1n+bytes, L.unmet(L.allocate(is_made, asked, now, memory))) == True{} : Bool}

def allocating_keeps_a_wait(is_made, asked, now, memory, bytes, waits, goes_on):
  match is_made memory:
    case True{} L.Memory{_, _, _, _, _, +was, _}:
      a_made_allocation_keeps_a_larger_wait(Nat.is_le(was, asked), was, asked, bytes, {==}, waits, goes_on)
    case False{} L.Memory{_, _, _, _, _, +was, +on}: a_refused_allocation_keeps_a_wait(on, bytes, asked, was, waits)

law growing_keeps_a_wait:
  for +is_made: Bool
  for +counted: Bool
  for +adds: Nat
  for +whole: Nat
  for +now: Nat
  for +memory: L.Memory
  for +bytes: Nat
  for +waits: {Nat.is_le(1n+bytes, L.unmet(memory)) == True{} : Bool}
  for +goes_on: {Bool.not(Bool.and(is_made, Nat.is_le(1n+bytes, whole))) == True{} : Bool}
  {Nat.is_le(1n+bytes, L.unmet(L.grow(is_made, counted, adds, whole, now, memory))) == True{} : Bool}

def growing_keeps_a_wait(is_made, counted, adds, whole, now, memory, bytes, waits, goes_on):
  match is_made memory:
    case True{} L.Memory{_, _, _, _, _, +was, _}:
      a_made_allocation_keeps_a_larger_wait(Nat.is_le(was, whole), was, whole, bytes, {==}, waits, goes_on)
    case False{} L.Memory{_, _, _, _, _, +was, +on}:
      a_refused_allocation_keeps_a_wait(Bool.or(on, counted), bytes, adds, was, waits)

law a_step_keeps_a_wait:
  for +change: L.Step
  for +memory: L.Memory
  for +bytes: Nat
  for +waits: {Nat.is_le(1n+bytes, L.unmet(memory)) == True{} : Bool}
  for +goes_on: {Bool.not(L.ends_wait(change, 1n+bytes, memory)) == True{} : Bool}
  {Nat.is_le(1n+bytes, L.unmet(L.step(change, memory))) == True{} : Bool}

def a_step_keeps_a_wait(change, memory, bytes, waits, goes_on):
  match change memory:
    case L.Alloc{+asked, +place, +now} +whole:
      allocating_keeps_a_wait(L.made(asked, place, whole), asked, now, whole, bytes, waits, goes_on)
    case L.Grow{+adds, +grown, +place, +now} +whole:
      growing_keeps_a_wait(L.made(adds, place, whole), L.counted(adds, whole), adds, grown, now, whole, bytes, waits,
        goes_on)
    case L.Release{_, _} L.Memory{_, _, _, _, _, _, _}: waits
    case L.Freeing{_} L.Memory{_, _, _, _, _, _, _}: waits
    case L.Marks{_, _, _} L.Memory{_, _, _, _, _, _, _}: goes_on
    case L.Forget{} L.Memory{_, _, _, _, _, _, _}: goes_on

law a_history_keeps_a_wait:
  for +steps: List<&2, L.Step>
  for +memory: L.Memory
  for +bytes: Nat
  for +waits: {Nat.is_le(1n+bytes, L.unmet(memory)) == True{} : Bool}
  for +goes_on: {L.still_waits(steps, 1n+bytes, memory) == True{} : Bool}
  {Nat.is_le(1n+bytes, L.unmet(L.run(steps, memory))) == True{} : Bool}

def a_history_keeps_a_wait(steps, memory, bytes, waits, goes_on):
  match steps:
    case Nil{}: waits
    case +change <> +rest:
      +next = L.step(change, memory)
      +here = Bool.not(L.ends_wait(change, 1n+bytes, memory))
      +later = L.still_waits(rest, 1n+bytes, next)
      +both : {Bool.and(here, later) == True{} : Bool} = goes_on
      a_history_keeps_a_wait(rest, next, bytes,
        a_step_keeps_a_wait(change, memory, bytes, waits, O.first_of_both(here, later, both)),
        O.second_of_both(here, later, both))

law a_refusal_starts_a_wait:
  for +is_made: Bool
  for +bytes: Nat
  for +now: Nat
  for +memory: L.Memory
  for +refused: {is_made == False{} : Bool}
  for +started: {L.freeing(memory) == False{} : Bool}
  {Nat.is_le(1n+bytes, L.unmet(L.allocate(is_made, 1n+bytes, now, memory))) == True{} : Bool}

def a_refusal_starts_a_wait(is_made, bytes, now, memory, refused, started):
  match is_made memory:
    case True{} +whole:
      O.not_both(Nat.is_le(1n+bytes, L.unmet(L.allocate(True{}, 1n+bytes, now, whole))), True{},
        Equal.sym(Bool, True{}, False{}, refused))
    case False{} L.Memory{_, _, _, _, _, +was, False{}}: O.first_is_no_more_than_the_larger(1n+bytes, was)
    case False{} L.Memory{_, _, _, _, _, +was, True{}}:
      O.not_both(Nat.is_le(1n+bytes, was), True{}, Equal.sym(Bool, True{}, False{}, started))

def L.a_refused_allocation_waits_through_later_ones(bytes, place, now, memory, steps, refused, started, waits):
  +next = L.step(L.Alloc{1n+bytes, place, now}, memory)
  a_wait_refuses_new_work(bytes, L.run(steps, next),
    a_history_keeps_a_wait(steps, next, bytes,
      a_refusal_starts_a_wait(L.made(1n+bytes, place, memory), bytes, now, memory, refused, started), waits))

law made_leaves:
  for +memory: L.Memory
  for +asked: Nat
  for +now: Nat
  {L.unmet(L.allocate(True{}, asked, now, memory)) ==
    L.after_made(Nat.is_le(L.unmet(memory), asked), L.unmet(memory)) : Nat}

def made_leaves(memory, asked, now):
  match memory:
    case L.Memory{_, _, _, _, _, _, _}: {==}

# What an allocation that is made leaves of a wait of a known size.
law made_leaves_of:
  for +was: Nat
  for +asked: Nat
  for +place: Bool
  for +now: Nat
  for +memory: L.Memory
  for +enough: Bool
  for +waiting: {L.unmet(memory) == was : Nat}
  for +is_made: {L.made(asked, place, memory) == True{} : Bool}
  for +which: {Nat.is_le(was, asked) == enough : Bool}
  {L.unmet(L.step(L.Alloc{asked, place, now}, memory)) == L.after_made(enough, was) : Nat}

def made_leaves_of(was, asked, place, now, memory, enough, waiting, is_made, which):
  Equal.trans(Nat, L.unmet(L.allocate(L.made(asked, place, memory), asked, now, memory)),
    L.unmet(L.allocate(True{}, asked, now, memory)), L.after_made(enough, was),
    Equal.cong(Bool, Nat, x => L.unmet(L.allocate(x, asked, now, memory)), L.made(asked, place, memory), True{}, is_made),
    Equal.trans(Nat, L.unmet(L.allocate(True{}, asked, now, memory)),
      L.after_made(Nat.is_le(L.unmet(memory), asked), L.unmet(memory)), L.after_made(enough, was),
      made_leaves(memory, asked, now),
      Equal.trans(Nat, L.after_made(Nat.is_le(L.unmet(memory), asked), L.unmet(memory)),
        L.after_made(Nat.is_le(was, asked), was), L.after_made(enough, was),
        Equal.cong(Nat, Nat, x => L.after_made(Nat.is_le(x, asked), x), L.unmet(memory), was, waiting),
        Equal.cong(Bool, Nat, x => L.after_made(x, was), Nat.is_le(was, asked), enough, which))))

law one_more_is_larger:
  for +a: Nat
  for +gap: Nat
  {Nat.is_le(1n+Nat.add(a, gap), a) == False{} : Bool}

def one_more_is_larger(a, gap):
  match a:
    case 0n: {==}
    case 1n+n: one_more_is_larger(n, gap)

def L.a_smaller_allocation_does_not_end_the_wait(bytes, gap, place, now, memory, waiting, is_made):
  made_leaves_of(1n+Nat.add(bytes, gap), bytes, place, now, memory, False{}, waiting, is_made,
    one_more_is_larger(bytes, gap))

def L.an_allocation_as_large_ends_the_wait(was, extra, place, now, memory, waiting, is_made):
  made_leaves_of(was, Nat.add(was, extra), place, now, memory, True{}, waiting, is_made, O.more_is_more(was, extra))

law grown_leaves:
  for +memory: L.Memory
  for +counted: Bool
  for +adds: Nat
  for +whole: Nat
  for +now: Nat
  {L.unmet(L.grow(True{}, counted, adds, whole, now, memory)) ==
    L.after_made(Nat.is_le(L.unmet(memory), whole), L.unmet(memory)) : Nat}

def grown_leaves(memory, counted, adds, whole, now):
  match memory:
    case L.Memory{_, _, _, _, _, _, _}: {==}

def L.a_block_grown_as_large_ends_the_wait(was, extra, adds, place, now, memory, waiting, is_made):
  Equal.trans(Nat, L.unmet(L.grow(L.made(adds, place, memory), L.counted(adds, memory), adds, Nat.add(was, extra), now, memory)),
    L.unmet(L.grow(True{}, L.counted(adds, memory), adds, Nat.add(was, extra), now, memory)), L.after_made(True{}, was),
    Equal.cong(Bool, Nat, x => L.unmet(L.grow(x, L.counted(adds, memory), adds, Nat.add(was, extra), now, memory)), L.made(adds, place, memory),
      True{}, is_made),
    Equal.trans(Nat, L.unmet(L.grow(True{}, L.counted(adds, memory), adds, Nat.add(was, extra), now, memory)),
      L.after_made(Nat.is_le(L.unmet(memory), Nat.add(was, extra)), L.unmet(memory)), L.after_made(True{}, was),
      grown_leaves(memory, L.counted(adds, memory), adds, Nat.add(was, extra), now),
      Equal.trans(Nat, L.after_made(Nat.is_le(L.unmet(memory), Nat.add(was, extra)), L.unmet(memory)),
        L.after_made(Nat.is_le(was, Nat.add(was, extra)), was), L.after_made(True{}, was),
        Equal.cong(Nat, Nat, x => L.after_made(Nat.is_le(x, Nat.add(was, extra)), x), L.unmet(memory), was, waiting),
        Equal.cong(Bool, Nat, x => L.after_made(x, was), Nat.is_le(was, Nat.add(was, extra)), True{},
          O.more_is_more(was, extra)))))

def L.forgetting_ends_the_wait(memory):
  match memory:
    case L.Memory{_, _, _, _, _, _, _}: {==}

law made_leaves_no_more:
  for +enough: Bool
  for +was: Nat
  {Nat.is_le(L.after_made(enough, was), was) == True{} : Bool}

def made_leaves_no_more(enough, was):
  match enough:
    case True{}: O.least(was)
    case False{}: O.same(was)

law allocating_to_free_leaves_no_more:
  for +is_made: Bool
  for +asked: Nat
  for +now: Nat
  for +memory: L.Memory
  for +frees: {L.freeing(memory) == True{} : Bool}
  {Nat.is_le(L.unmet(L.allocate(is_made, asked, now, memory)), L.unmet(memory)) == True{} : Bool}

def allocating_to_free_leaves_no_more(is_made, asked, now, memory, frees):
  match is_made memory:
    case True{} L.Memory{_, _, _, _, _, +was, _}: made_leaves_no_more(Nat.is_le(was, asked), was)
    case False{} L.Memory{_, _, _, _, _, +was, True{}}: O.same(was)
    case False{} L.Memory{_, _, _, _, _, +was, False{}}:
      O.not_both(Nat.is_le(Nat.max(asked, was), was), True{}, frees)

law growing_to_free_leaves_no_more:
  for +is_made: Bool
  for +counted: Bool
  for +adds: Nat
  for +whole: Nat
  for +now: Nat
  for +memory: L.Memory
  for +frees: {L.freeing(memory) == True{} : Bool}
  {Nat.is_le(L.unmet(L.grow(is_made, counted, adds, whole, now, memory)), L.unmet(memory)) == True{} : Bool}

def growing_to_free_leaves_no_more(is_made, counted, adds, whole, now, memory, frees):
  match is_made memory:
    case True{} L.Memory{_, _, _, _, _, +was, _}: made_leaves_no_more(Nat.is_le(was, whole), was)
    case False{} L.Memory{_, _, _, _, _, +was, True{}}: O.same(was)
    case False{} L.Memory{_, _, _, _, _, +was, False{}}:
      O.not_both(Nat.is_le(L.after_refused(counted, adds, was), was), True{}, frees)

def L.work_that_frees_never_starts_a_wait(change, memory, frees):
  match change memory:
    case L.Alloc{+asked, +place, +now} +whole:
      allocating_to_free_leaves_no_more(L.made(asked, place, whole), asked, now, whole, frees)
    case L.Grow{+adds, +grown, +place, +now} +whole:
      growing_to_free_leaves_no_more(L.made(adds, place, whole), L.counted(adds, whole), adds, grown, now, whole, frees)
    case L.Release{_, _} L.Memory{_, _, _, _, _, +was, _}: O.same(was)
    case L.Freeing{_} L.Memory{_, _, _, _, _, +was, _}: O.same(was)
    case L.Marks{_, _, _} L.Memory{_, _, _, _, _, +was, _}: O.least(was)
    case L.Forget{} L.Memory{_, _, _, _, _, +was, _}: O.least(was)

def L.new_work_starts_below_the_soft_limit_when_nothing_waits(hard, limit, count, above, gap, on):
  Equal.cong(Bool, Bool, x => Bool.or(x, False{}), Nat.is_le(1n+Nat.add(Nat.add(count, above), gap), Nat.add(count, above)),
    False{}, one_more_is_larger(Nat.add(count, above), gap))

def L.new_work_is_refused_when_the_soft_limit_is_in_use(soft, hard, limit, count, above, was, on, reached):
  Equal.cong(Bool, Bool, x => Bool.or(x, L.some(was)), Nat.is_le(soft, Nat.add(count, above)), True{}, reached)

def L.new_work_is_refused_while_an_allocation_waits(soft, hard, limit, count, above, was, on):
  either_way_true(Nat.is_le(soft, Nat.add(count, above)))

def L.new_work_is_refused_when_the_count_reaches_the_soft_limit(soft, hard, limit, count, above, was, on, reached):
  L.new_work_is_refused_when_the_soft_limit_is_in_use(soft, hard, limit, count, above, was, on,
    O.onward(soft, count, Nat.add(count, above), reached, O.more_is_more(count, above)))

law nothing_stays_nothing:
  for +enough: Bool
  for +was: Nat
  for +none: {was == 0n : Nat}
  {L.after_made(enough, was) == 0n : Nat}

def nothing_stays_nothing(enough, was, none):
  match enough:
    case True{}: {==}
    case False{}: none

law made_from_nothing_leaves_nothing:
  for +is_made: Bool
  for +asked: Nat
  for +now: Nat
  for +memory: L.Memory
  for +none: {L.unmet(memory) == 0n : Nat}
  for +all: {is_made == True{} : Bool}
  {L.unmet(L.allocate(is_made, asked, now, memory)) == 0n : Nat}

def made_from_nothing_leaves_nothing(is_made, asked, now, memory, none, all):
  match is_made memory:
    case True{} L.Memory{_, _, _, _, _, +was, _}: nothing_stays_nothing(Nat.is_le(was, asked), was, none)
    case False{} +whole:
      Equal.cong(Bool, Nat, x => Bool.pick(Nat, x, 0n, L.unmet(L.allocate(False{}, asked, now, whole))), False{}, True{},
        all)

law grown_from_nothing_leaves_nothing:
  for +is_made: Bool
  for +counted: Bool
  for +adds: Nat
  for +whole: Nat
  for +now: Nat
  for +memory: L.Memory
  for +none: {L.unmet(memory) == 0n : Nat}
  for +all: {is_made == True{} : Bool}
  {L.unmet(L.grow(is_made, counted, adds, whole, now, memory)) == 0n : Nat}

def grown_from_nothing_leaves_nothing(is_made, counted, adds, whole, now, memory, none, all):
  match is_made memory:
    case True{} L.Memory{_, _, _, _, _, +was, _}: nothing_stays_nothing(Nat.is_le(was, whole), was, none)
    case False{} +state:
      Equal.cong(Bool, Nat, x => Bool.pick(Nat, x, 0n, L.unmet(L.grow(False{}, counted, adds, whole, now, state))), False{}, True{},
        all)

def L.a_history_with_no_refusal_leaves_nothing_waiting(steps, memory, none, all):
  match steps memory:
    case Nil{} _: none
    case L.Alloc{+bytes, +place, +now} <> +rest +whole:
      +here = L.made(bytes, place, whole)
      +next = L.allocate(here, bytes, now, whole)
      +both : {Bool.and(here, L.makes_all(rest, next)) == True{} : Bool} = all
      L.a_history_with_no_refusal_leaves_nothing_waiting(rest, next,
        made_from_nothing_leaves_nothing(here, bytes, now, whole, none, O.first_of_both(here, L.makes_all(rest, next), both)),
        O.second_of_both(here, L.makes_all(rest, next), both))
    case L.Grow{+adds, +grown, +place, +now} <> +rest +whole:
      +here = L.made(adds, place, whole)
      +next = L.grow(here, L.counted(adds, whole), adds, grown, now, whole)
      +both : {Bool.and(here, L.makes_all(rest, next)) == True{} : Bool} = all
      L.a_history_with_no_refusal_leaves_nothing_waiting(rest, next,
        grown_from_nothing_leaves_nothing(here, L.counted(adds, whole), adds, grown, now, whole, none,
          O.first_of_both(here, L.makes_all(rest, next), both)),
        O.second_of_both(here, L.makes_all(rest, next), both))
    case L.Release{+bytes, +now} <> +rest L.Memory{+soft, +hard, +limit, +count, +above, +was, +on}:
      L.a_history_with_no_refusal_leaves_nothing_waiting(rest,
        L.Memory{soft, hard, limit, Nat.sub(count, bytes), now, was, on}, none, all)
    case L.Freeing{+now} <> +rest L.Memory{+soft, +hard, +limit, +count, +above, +was, +on}:
      L.a_history_with_no_refusal_leaves_nothing_waiting(rest, L.Memory{soft, hard, limit, count, above, was, now}, none,
        all)
    case L.Marks{+a, +b, +c} <> +rest L.Memory{+soft, +hard, +limit, +count, +above, +was, +on}:
      L.a_history_with_no_refusal_leaves_nothing_waiting(rest, L.Memory{a, b, c, count, above, 0n, on}, {==}, all)
    case L.Forget{} <> +rest L.Memory{+soft, +hard, +limit, +count, +above, +was, +on}:
      L.a_history_with_no_refusal_leaves_nothing_waiting(rest, L.Memory{soft, hard, limit, count, above, 0n, on}, {==},
        all)

def L.a_large_refusal_outlasts_a_small_one(): {==}

law no_allocation:
  for +room: Bool
  for +bytes: Nat
  for +now: Nat
  for +memory: L.Memory
  {L.charged(L.allocate(Bool.and(room, False{}), bytes, now, memory)) == L.charged(memory) : Nat}

def no_allocation(room, bytes, now, memory):
  match room memory:
    case True{} L.Memory{_, _, _, _, _, _, _}: {==}
    case False{} L.Memory{_, _, _, _, _, _, _}: {==}

def L.an_allocation_without_a_place_charges_nothing(memory, bytes, now):
  no_allocation(L.counted(bytes, memory), bytes, now, memory)

law no_growth:
  for +room: Bool
  for +adds: Nat
  for +whole: Nat
  for +now: Nat
  for +memory: L.Memory
  {L.charged(L.grow(Bool.and(room, False{}), room, adds, whole, now, memory)) == L.charged(memory) : Nat}

def no_growth(room, adds, whole, now, memory):
  match room memory:
    case True{} L.Memory{_, _, _, _, _, _, _}: {==}
    case False{} L.Memory{_, _, _, _, _, _, _}: {==}

def L.a_growth_without_a_place_keeps_the_old_charge(memory, adds, whole, now):
  no_growth(L.counted(adds, memory), adds, whole, now, memory)

def L.a_held_retry_keeps_its_request(waiting, memory):
  match waiting:
    case True{}: {==}
    case False{}: {==}

def L.a_measured_wait_keeps_its_request(held, memory):
  match held:
    case True{}: {==}
    case False{}: {==}

def or_nothing(+value: Bool) -> {Bool.or(value, False{}) == value : Bool}:
  match value:
    case True{}: {==}
    case False{}: {==}

def L.the_last_idle_tick_reopens_admission_only_below_soft(soft, hard, limit, count, above, was, on):
  or_nothing(Nat.is_le(soft, Nat.add(count, above)))
