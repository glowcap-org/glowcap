import Base
import ./LAWS.bend as L
import ./COST_PROOF.bend as Cost
import ./KEPT_PROOF.bend as Kept

law sum_associates:
  for +a: Nat
  for +b: Nat
  for +c: Nat
  {Nat.add(Nat.add(a, b), c) == Nat.add(a, Nat.add(b, c)) : Nat}

def sum_associates(a, b, c):
  match a:
    case 0n: {==}
    case 1n+n: Equal.cong(Nat, Nat, x => 1n+x, Nat.add(Nat.add(n, b), c), Nat.add(n, Nat.add(b, c)),
      sum_associates(n, b, c))

law add_after:
  for +a: Nat
  for +b: Nat
  {Nat.add(a, 1n+b) == 1n+Nat.add(a, b) : Nat}

def add_after(a, b):
  match a:
    case 0n: {==}
    case 1n+n: Equal.cong(Nat, Nat, x => 1n+x, Nat.add(n, 1n+b), 1n+Nat.add(n, b), add_after(n, b))

# One block of the joined size spans what the two blocks and their headers do.
law a_join_spans_both:
  for +header: Nat
  for +one: Nat
  for +two: Nat
  for +rest: Nat
  {Nat.add(Nat.add(header, Nat.add(Nat.add(one, header), two)), rest) ==
    Nat.add(Nat.add(header, one), Nat.add(Nat.add(header, two), rest)) : Nat}

def a_join_spans_both(header, one, two, rest):
  +tail = Nat.add(header, Nat.add(two, rest))
  +flat = Nat.add(header, Nat.add(one, tail))
  Equal.trans(Nat,
    Nat.add(Nat.add(header, Nat.add(Nat.add(one, header), two)), rest), flat,
    Nat.add(Nat.add(header, one), Nat.add(Nat.add(header, two), rest)),
    Equal.trans(Nat,
      Nat.add(Nat.add(header, Nat.add(Nat.add(one, header), two)), rest),
      Nat.add(header, Nat.add(Nat.add(Nat.add(one, header), two), rest)), flat,
      sum_associates(header, Nat.add(Nat.add(one, header), two), rest),
      Equal.cong(Nat, Nat, x => Nat.add(header, x),
        Nat.add(Nat.add(Nat.add(one, header), two), rest), Nat.add(one, tail),
        Equal.trans(Nat,
          Nat.add(Nat.add(Nat.add(one, header), two), rest),
          Nat.add(Nat.add(one, header), Nat.add(two, rest)), Nat.add(one, tail),
          sum_associates(Nat.add(one, header), two, rest),
          sum_associates(one, header, Nat.add(two, rest))))),
    Equal.sym(Nat, Nat.add(Nat.add(header, one), Nat.add(Nat.add(header, two), rest)), flat,
      Equal.trans(Nat,
        Nat.add(Nat.add(header, one), Nat.add(Nat.add(header, two), rest)),
        Nat.add(Nat.add(header, one), tail), flat,
        Equal.cong(Nat, Nat, x => Nat.add(Nat.add(header, one), x),
          Nat.add(Nat.add(header, two), rest), tail, sum_associates(header, two, rest)),
        sum_associates(header, one, tail))))

# Later blocks with the same total can stand in for each other.
law same_total:
  for +header: Nat
  for +before: List<&2, L.Block>
  for +one: List<&2, L.Block>
  for +two: List<&2, L.Block>
  for same: {L.total(header, one) == L.total(header, two) : Nat}
  {L.total(header, L.whole(before, one)) == L.total(header, L.whole(before, two)) : Nat}

def same_total(header, before, one, two, same):
  match before:
    case Nil{}: same
    case +block <> +rest:
      same_total(header, rest, block <> one, block <> two,
        Equal.cong(Nat, Nat, x => Nat.add(Nat.add(header, L.size(block)), x),
          L.total(header, one), L.total(header, two), same))

law joining_next_keeps_every_byte:
  for +header: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  {L.total(header, L.join_next(header, bytes, after)) ==
    Nat.add(Nat.add(header, bytes), L.total(header, after)) : Nat}

def joining_next_keeps_every_byte(header, bytes, after):
  match after:
    case Nil{}: {==}
    case L.Free{+next} <> +rest: a_join_spans_both(header, bytes, next, L.total(header, rest))
    case L.Used{_} <> _: {==}
    case L.Kept{_} <> _: {==}

def L.freeing_a_block_keeps_every_byte(header, before, bytes, after):
  match before:
    case Nil{}: joining_next_keeps_every_byte(header, bytes, after)
    case L.Used{+earlier} <> +rest:
      +freed = L.join_next(header, bytes, after)
      same_total(header, rest, L.Used{earlier} <> freed, L.Used{earlier} <> L.Used{bytes} <> after,
        Equal.cong(Nat, Nat, x => Nat.add(Nat.add(header, earlier), x),
          L.total(header, freed), L.total(header, L.Used{bytes} <> after),
          joining_next_keeps_every_byte(header, bytes, after)))
    case L.Kept{+earlier} <> +rest:
      +freed = L.join_next(header, bytes, after)
      same_total(header, rest, L.Kept{earlier} <> freed, L.Kept{earlier} <> L.Used{bytes} <> after,
        Equal.cong(Nat, Nat, x => Nat.add(Nat.add(header, earlier), x),
          L.total(header, freed), L.total(header, L.Used{bytes} <> after),
          joining_next_keeps_every_byte(header, bytes, after)))
    case L.Free{+earlier} <> +rest:
      +freed = L.join_next(header, bytes, after)
      same_total(header, rest, L.join_next(header, earlier, freed), L.Free{earlier} <> L.Used{bytes} <> after,
        Equal.trans(Nat, L.total(header, L.join_next(header, earlier, freed)),
          Nat.add(Nat.add(header, earlier), L.total(header, freed)),
          Nat.add(Nat.add(header, earlier), L.total(header, L.Used{bytes} <> after)),
          joining_next_keeps_every_byte(header, earlier, freed),
          Equal.cong(Nat, Nat, x => Nat.add(Nat.add(header, earlier), x),
            L.total(header, freed), L.total(header, L.Used{bytes} <> after),
            joining_next_keeps_every_byte(header, bytes, after))))

# A need and what is left of a size add up to the size.
def paid(need: Nat, bytes: Nat, spare: L.Room) -> Nat:
  match spare:
    case L.Short{}: bytes
    case L.Left{rest}: Nat.add(need, rest)

law paid_one_more:
  for +need: Nat
  for +bytes: Nat
  for +spare: L.Room
  {paid(1n+need, 1n+bytes, spare) == 1n+paid(need, bytes, spare) : Nat}

def paid_one_more(need, bytes, spare):
  match spare:
    case L.Short{}: {==}
    case L.Left{_}: {==}

law room_adds_up:
  for +need: Nat
  for +bytes: Nat
  {paid(need, bytes, L.room(need, bytes)) == bytes : Nat}

def room_adds_up(need, bytes):
  match need bytes:
    case 0n _: {==}
    case 1n+_ 0n: {==}
    case 1n+n 1n+b:
      Equal.trans(Nat, paid(1n+n, 1n+b, L.room(n, b)), 1n+paid(n, b, L.room(n, b)), 1n+b,
        paid_one_more(n, b, L.room(n, b)),
        Equal.cong(Nat, Nat, x => 1n+x, paid(n, b, L.room(n, b)), b, room_adds_up(n, b)))

# Two blocks cut from one span what the one did.
law a_split_spans_the_same:
  for +header: Nat
  for +one: Nat
  for +two: Nat
  for +bytes: Nat
  for +rest: Nat
  for sum: {Nat.add(Nat.add(one, header), two) == bytes : Nat}
  {Nat.add(Nat.add(header, one), Nat.add(Nat.add(header, two), rest)) == Nat.add(Nat.add(header, bytes), rest) : Nat}

def a_split_spans_the_same(header, one, two, bytes, rest, sum):
  +joined = Nat.add(Nat.add(one, header), two)
  +split = Nat.add(Nat.add(header, one), Nat.add(Nat.add(header, two), rest))
  Equal.trans(Nat, split, Nat.add(Nat.add(header, joined), rest), Nat.add(Nat.add(header, bytes), rest),
    Equal.sym(Nat, Nat.add(Nat.add(header, joined), rest), split, a_join_spans_both(header, one, two, rest)),
    Equal.cong(Nat, Nat, x => Nat.add(Nat.add(header, x), rest), joined, bytes, sum))

law cut_to_keeps_every_byte:
  for +spare: L.Room
  for +header: Nat
  for +before: List<&2, L.Block>
  for +kept: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  for sum: {paid(Nat.add(kept, header), bytes, spare) == bytes : Nat}
  {L.total(header, L.cut_to(spare, header, before, kept, bytes, after)) ==
    L.total(header, L.whole(before, L.Used{bytes} <> after)) : Nat}

def cut_to_keeps_every_byte(spare, header, before, kept, bytes, after, sum):
  match spare:
    case L.Short{}: {==}
    case L.Left{+rest}:
      Equal.trans(Nat,
        L.total(header, L.release(header, L.Used{kept} <> before, rest, after)),
        L.total(header, L.whole(before, L.Used{kept} <> L.Used{rest} <> after)),
        L.total(header, L.whole(before, L.Used{bytes} <> after)),
        L.freeing_a_block_keeps_every_byte(header, L.Used{kept} <> before, rest, after),
        same_total(header, before, L.Used{kept} <> L.Used{rest} <> after, L.Used{bytes} <> after,
          a_split_spans_the_same(header, kept, rest, bytes, L.total(header, after), sum)))

def L.cutting_a_block_keeps_every_byte(header, before, kept, bytes, after):
  cut_to_keeps_every_byte(L.room(Nat.add(kept, header), bytes), header, before, kept, bytes, after,
    room_adds_up(Nat.add(kept, header), bytes))

law lead_to_keeps_every_byte:
  for +spare: L.Room
  for +header: Nat
  for +before: List<&2, L.Block>
  for +ahead: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  for sum: {paid(Nat.add(ahead, header), bytes, spare) == bytes : Nat}
  {L.total(header, L.lead_to(spare, before, ahead, bytes, after)) ==
    L.total(header, L.whole(before, L.Free{bytes} <> after)) : Nat}

def lead_to_keeps_every_byte(spare, header, before, ahead, bytes, after, sum):
  match spare:
    case L.Short{}: {==}
    case L.Left{+rest}:
      same_total(header, before, L.Free{ahead} <> L.Used{rest} <> after, L.Free{bytes} <> after,
        a_split_spans_the_same(header, ahead, rest, bytes, L.total(header, after), sum))

# The growing block with what it took, and the blocks after that.
def grown_pool(growth: L.Growth, bytes: Nat, after: List<&2, L.Block>) -> List<&2, L.Block>:
  match growth:
    case L.Stuck{}: L.Used{bytes} <> after
    case L.Grown{_, all, rest}: L.Used{all} <> rest

law taking_a_block_keeps_every_byte:
  for +enough: Bool
  for +growth: L.Growth
  for +header: Nat
  for +bytes: Nat
  for +next: Nat
  for +block: L.Block
  for +rest: List<&2, L.Block>
  for +size: {L.size(block) == next : Nat}
  for +later: {L.total(header, grown_pool(growth, Nat.add(Nat.add(bytes, header), next), rest)) ==
    L.total(header, L.Used{Nat.add(Nat.add(bytes, header), next)} <> rest) : Nat}
  {L.total(header, grown_pool(L.grown_or(enough, bytes, block <> rest, L.one_more(growth)), bytes, block <> rest)) ==
    L.total(header, L.Used{bytes} <> block <> rest) : Nat}

def taking_a_block_keeps_every_byte(enough, growth, header, bytes, next, block, rest, size, later):
  match enough growth:
    case True{} _: {==}
    case False{} L.Stuck{}: {==}
    case False{} L.Grown{_, +all, +left}:
      %Equal.sym(Nat, L.size(block), next, size) : {
        L.total(header, L.Used{all} <> left) ==
          Nat.add(Nat.add(header, bytes), Nat.add(Nat.add(header, _), L.total(header, rest))) : Nat}
      Equal.trans(Nat, L.total(header, L.Used{all} <> left),
        L.total(header, L.Used{Nat.add(Nat.add(bytes, header), next)} <> rest),
        Nat.add(Nat.add(header, bytes), Nat.add(Nat.add(header, next), L.total(header, rest))), later,
        a_join_spans_both(header, bytes, next, L.total(header, rest)))

law taking_none_keeps_every_byte:
  for +enough: Bool
  for +header: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  {L.total(header, grown_pool(L.grown_or(enough, bytes, after, L.Stuck{}), bytes, after)) ==
    L.total(header, L.Used{bytes} <> after) : Nat}

def taking_none_keeps_every_byte(enough, header, bytes, after):
  match enough:
    case True{}: {==}
    case False{}: {==}

law growing_keeps_every_byte:
  for +header: Nat
  for +size: Nat
  for +after: List<&2, L.Block>
  for +bytes: Nat
  {L.total(header, grown_pool(L.grow(header, size, after, bytes), bytes, after)) ==
    L.total(header, L.Used{bytes} <> after) : Nat}

def growing_keeps_every_byte(header, size, after, bytes):
  match after:
    case Nil{}: taking_none_keeps_every_byte(Nat.is_le(size, bytes), header, bytes, Nil{})
    case L.Used{+next} <> +rest:
      taking_none_keeps_every_byte(Nat.is_le(size, bytes), header, bytes, L.Used{next} <> rest)
    case L.Free{+next} <> +rest:
      +more = Nat.add(Nat.add(bytes, header), next)
      taking_a_block_keeps_every_byte(Nat.is_le(size, bytes), L.grow(header, size, rest, more), header, bytes, next,
        L.Free{next}, rest, {==}, growing_keeps_every_byte(header, size, rest, more))
    case L.Kept{+next} <> +rest:
      +more = Nat.add(Nat.add(bytes, header), next)
      taking_a_block_keeps_every_byte(Nat.is_le(size, bytes), L.grow(header, size, rest, more), header, bytes, next,
        L.Kept{next}, rest, {==}, growing_keeps_every_byte(header, size, rest, more))

law a_resize_keeps_every_byte:
  for +growth: L.Growth
  for +header: Nat
  for +before: List<&2, L.Block>
  for +size: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  for +grown: {L.total(header, grown_pool(growth, bytes, after)) == L.total(header, L.Used{bytes} <> after) : Nat}
  {L.total(header, L.resize_to(growth, header, before, size, bytes, after)) ==
    L.total(header, L.whole(before, L.Used{bytes} <> after)) : Nat}

def a_resize_keeps_every_byte(growth, header, before, size, bytes, after, grown):
  match growth:
    case L.Stuck{}: {==}
    case L.Grown{_, +all, +rest}:
      Equal.trans(Nat, L.total(header, L.cut(header, before, size, all, rest)),
        L.total(header, L.whole(before, L.Used{all} <> rest)), L.total(header, L.whole(before, L.Used{bytes} <> after)),
        L.cutting_a_block_keeps_every_byte(header, before, size, all, rest),
        same_total(header, before, L.Used{all} <> rest, L.Used{bytes} <> after, grown))

law acting_keeps_every_byte:
  for +header: Nat
  for +before: List<&2, L.Block>
  for +act: L.Act
  for +block: L.Block
  for +after: List<&2, L.Block>
  {L.total(header, L.act_on(header, before, act, block, after)) ==
    L.total(header, L.whole(before, block <> after)) : Nat}

def acting_keeps_every_byte(header, before, act, block, after):
  match act block:
    case L.Cut{+kept} L.Used{+bytes}: L.cutting_a_block_keeps_every_byte(header, before, kept, bytes, after)
    case L.Cut{+kept} L.Free{+bytes}:
      Equal.trans(Nat, L.total(header, L.cut(header, before, kept, bytes, after)),
        L.total(header, L.whole(before, L.Used{bytes} <> after)),
        L.total(header, L.whole(before, L.Free{bytes} <> after)),
        L.cutting_a_block_keeps_every_byte(header, before, kept, bytes, after),
        same_total(header, before, L.Used{bytes} <> after, L.Free{bytes} <> after, {==}))
    case L.Lead{+ahead} L.Free{+bytes}:
      lead_to_keeps_every_byte(L.room(Nat.add(ahead, header), bytes), header, before, ahead, bytes, after,
        room_adds_up(Nat.add(ahead, header), bytes))
    case L.Lead{_} L.Used{_}: {==}
    case L.Resize{_} L.Free{_}: {==}
    case L.Resize{+size} L.Used{+bytes}:
      a_resize_keeps_every_byte(L.grow(header, size, after, bytes), header, before, size, bytes, after,
        growing_keeps_every_byte(header, size, after, bytes))
    case L.Cut{_} L.Kept{_}: {==}
    case L.Lead{_} L.Kept{_}: {==}
    case L.Resize{_} L.Kept{_}: {==}
    case L.Keep{} L.Free{_}: {==}
    case L.Keep{} L.Kept{_}: {==}
    case L.Reuse{} L.Free{_}: {==}
    case L.Reuse{} L.Used{_}: {==}
    case L.Join{} L.Free{_}: {==}
    case L.Join{} L.Used{_}: {==}
    case L.Keep{} L.Used{+bytes}: same_total(header, before, L.Kept{bytes} <> after, L.Used{bytes} <> after, {==})
    case L.Reuse{} L.Kept{+bytes}: same_total(header, before, L.Used{bytes} <> after, L.Kept{bytes} <> after, {==})
    case L.Join{} L.Kept{+bytes}:
      Equal.trans(Nat, L.total(header, L.release(header, before, bytes, after)),
        L.total(header, L.whole(before, L.Used{bytes} <> after)),
        L.total(header, L.whole(before, L.Kept{bytes} <> after)),
        L.freeing_a_block_keeps_every_byte(header, before, bytes, after),
        same_total(header, before, L.Used{bytes} <> after, L.Kept{bytes} <> after, {==}))

law acting_at_a_place_keeps_every_byte:
  for +header: Nat
  for +after: List<&2, L.Block>
  for +before: List<&2, L.Block>
  for +at: Nat
  for +act: L.Act
  {L.total(header, L.act_at(header, after, before, at, act)) == L.total(header, L.whole(before, after)) : Nat}

def acting_at_a_place_keeps_every_byte(header, after, before, at, act):
  match after at:
    case Nil{} _: {==}
    case +block <> +rest 0n: acting_keeps_every_byte(header, before, act, block, rest)
    case +block <> +rest 1n+n: acting_at_a_place_keeps_every_byte(header, rest, block <> before, n, act)

law either_way_keeps_every_byte:
  for +later: Nat
  for +header: Nat
  for +here: List<&2, L.Block>
  for +onward: List<&2, L.Block>
  for +sum: Nat
  for one: {L.total(header, here) == sum : Nat}
  for two: {L.total(header, onward) == sum : Nat}
  {L.total(header, L.unless_last(later, here, onward)) == sum : Nat}

def either_way_keeps_every_byte(later, header, here, onward, sum, one, two):
  match later:
    case 0n: one
    case 1n+_: two

law picking_keeps_every_byte:
  for +header: Nat
  for +after: List<&2, L.Block>
  for +before: List<&2, L.Block>
  for +pick: Nat
  {L.total(header, L.free_pick(header, after, before, pick)) == L.total(header, L.whole(before, after)) : Nat}

def picking_keeps_every_byte(header, after, before, pick):
  match after pick:
    case Nil{} _: {==}
    case L.Free{+bytes} <> +rest 0n: picking_keeps_every_byte(header, rest, L.Free{bytes} <> before, 0n)
    case L.Kept{+bytes} <> +rest 0n: picking_keeps_every_byte(header, rest, L.Kept{bytes} <> before, 0n)
    case L.Free{+bytes} <> +rest 1n+n: picking_keeps_every_byte(header, rest, L.Free{bytes} <> before, 1n+n)
    case L.Kept{+bytes} <> +rest 1n+n: picking_keeps_every_byte(header, rest, L.Kept{bytes} <> before, 1n+n)
    case L.Used{+bytes} <> +rest 0n: L.freeing_a_block_keeps_every_byte(header, before, bytes, rest)
    case L.Used{+bytes} <> +rest 1n+n:
      either_way_keeps_every_byte(L.count(L.in_use(rest)), header, L.release(header, before, bytes, rest),
        L.free_pick(header, rest, L.Used{bytes} <> before, n),
        L.total(header, L.whole(before, L.Used{bytes} <> rest)),
        L.freeing_a_block_keeps_every_byte(header, before, bytes, rest),
        picking_keeps_every_byte(header, rest, L.Used{bytes} <> before, n))

law a_step_keeps_every_byte:
  for +header: Nat
  for +change: L.Step
  for +pool: List<&2, L.Block>
  {L.total(header, L.step(header, change, pool)) == L.total(header, pool) : Nat}

def a_step_keeps_every_byte(header, change, pool):
  match change:
    case L.At{+place, +act}: acting_at_a_place_keeps_every_byte(header, pool, Nil{}, place, act)
    case L.Release{+pick}: picking_keeps_every_byte(header, pool, Nil{}, pick)

def L.every_history_keeps_every_byte(header, steps, pool):
  match steps:
    case Nil{}: {==}
    case +change <> +rest:
      +next = L.step(header, change, pool)
      Equal.trans(Nat, L.total(header, L.run(header, rest, next)), L.total(header, next), L.total(header, pool),
        L.every_history_keeps_every_byte(header, rest, next),
        a_step_keeps_every_byte(header, change, pool))

law same_use:
  for +before: List<&2, L.Block>
  for +one: List<&2, L.Block>
  for +two: List<&2, L.Block>
  for same: {L.in_use(one) == L.in_use(two) : List<&2, Nat>}
  {L.in_use(L.whole(before, one)) == L.in_use(L.whole(before, two)) : List<&2, Nat>}

def same_use(before, one, two, same):
  match before:
    case Nil{}: same
    case L.Free{+bytes} <> +rest: same_use(rest, L.Free{bytes} <> one, L.Free{bytes} <> two, same)
    case L.Kept{+bytes} <> +rest: same_use(rest, L.Kept{bytes} <> one, L.Kept{bytes} <> two, same)
    case L.Used{+bytes} <> +rest:
      same_use(rest, L.Used{bytes} <> one, L.Used{bytes} <> two,
        Equal.cong(List<&2, Nat>, List<&2, Nat>, x => bytes <> x, L.in_use(one), L.in_use(two), same))

law joining_next_uses_nothing:
  for +header: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  {L.in_use(L.join_next(header, bytes, after)) == L.in_use(after) : List<&2, Nat>}

def joining_next_uses_nothing(header, bytes, after):
  match after:
    case Nil{}: {==}
    case L.Free{_} <> _: {==}
    case L.Used{_} <> _: {==}
    case L.Kept{_} <> _: {==}

def L.freeing_a_block_changes_no_other_used_block(header, before, bytes, after):
  match before:
    case Nil{}: joining_next_uses_nothing(header, bytes, after)
    case L.Used{+earlier} <> +rest:
      +freed = L.join_next(header, bytes, after)
      same_use(L.Used{earlier} <> rest, freed, after, joining_next_uses_nothing(header, bytes, after))
    case L.Kept{+earlier} <> +rest:
      +freed = L.join_next(header, bytes, after)
      same_use(L.Kept{earlier} <> rest, freed, after, joining_next_uses_nothing(header, bytes, after))
    case L.Free{+earlier} <> +rest:
      +freed = L.join_next(header, bytes, after)
      same_use(rest, L.join_next(header, earlier, freed), L.Free{earlier} <> after,
        Equal.trans(List<&2, Nat>, L.in_use(L.join_next(header, earlier, freed)), L.in_use(freed), L.in_use(after),
          joining_next_uses_nothing(header, earlier, freed),
          joining_next_uses_nothing(header, bytes, after)))

law room_past_the_need:
  for +need: Nat
  for +rest: Nat
  {L.room(need, Nat.add(need, rest)) == L.Left{rest} : L.Room}

def room_past_the_need(need, rest):
  match need:
    case 0n: {==}
    case 1n+n: room_past_the_need(n, rest)

def L.a_cut_uses_exactly_what_was_asked(header, before, kept, rest, after):
  +need = Nat.add(kept, header)
  +bytes = Nat.add(need, rest)
  Equal.trans(List<&2, Nat>,
    L.in_use(L.cut_to(L.room(need, bytes), header, before, kept, bytes, after)),
    L.in_use(L.release(header, L.Used{kept} <> before, rest, after)),
    L.in_use(L.whole(before, L.Used{kept} <> after)),
    Equal.cong(L.Room, List<&2, Nat>, spare => L.in_use(L.cut_to(spare, header, before, kept, bytes, after)),
      L.room(need, bytes), L.Left{rest}, room_past_the_need(need, rest)),
    L.freeing_a_block_changes_no_other_used_block(header, L.Used{kept} <> before, rest, after))

# Later blocks that start alike and touch alike can stand in for each other.
law same_neighbors:
  for +before: List<&2, L.Block>
  for +one: List<&2, L.Block>
  for +two: List<&2, L.Block>
  for +start: {L.starts_free(one) == L.starts_free(two) : Nat}
  for +same: {L.touching(one) == L.touching(two) : Nat}
  {L.touching(L.whole(before, one)) == L.touching(L.whole(before, two)) : Nat}

def same_neighbors(before, one, two, start, same):
  match before:
    case Nil{}: same
    case L.Used{+bytes} <> +rest:
      same_neighbors(rest, L.Used{bytes} <> one, L.Used{bytes} <> two, {==}, same)
    case L.Kept{+bytes} <> +rest:
      same_neighbors(rest, L.Kept{bytes} <> one, L.Kept{bytes} <> two, {==}, same)
    case L.Free{+bytes} <> +rest:
      same_neighbors(rest, L.Free{bytes} <> one, L.Free{bytes} <> two, {==},
        Equal.trans(Nat, Nat.add(L.starts_free(one), L.touching(one)),
          Nat.add(L.starts_free(two), L.touching(one)), Nat.add(L.starts_free(two), L.touching(two)),
          Equal.cong(Nat, Nat, x => Nat.add(x, L.touching(one)), L.starts_free(one), L.starts_free(two), start),
          Equal.cong(Nat, Nat, x => Nat.add(L.starts_free(two), x), L.touching(one), L.touching(two), same)))

law joining_next_adds_no_neighbors:
  for +header: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  {L.touching(L.join_next(header, bytes, after)) == L.touching(after) : Nat}

def joining_next_adds_no_neighbors(header, bytes, after):
  match after:
    case Nil{}: {==}
    case L.Free{_} <> _: {==}
    case L.Used{_} <> _: {==}
    case L.Kept{_} <> _: {==}

law a_join_starts_free:
  for +header: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  {L.starts_free(L.join_next(header, bytes, after)) == 1n : Nat}

def a_join_starts_free(header, bytes, after):
  match after:
    case Nil{}: {==}
    case L.Free{_} <> _: {==}
    case L.Used{_} <> _: {==}
    case L.Kept{_} <> _: {==}

def L.freeing_a_block_adds_no_free_neighbors(header, before, bytes, after):
  match before:
    case Nil{}: joining_next_adds_no_neighbors(header, bytes, after)
    case L.Used{+earlier} <> +rest:
      +freed = L.join_next(header, bytes, after)
      same_neighbors(rest, L.Used{earlier} <> freed, L.Used{earlier} <> L.Used{bytes} <> after, {==},
        joining_next_adds_no_neighbors(header, bytes, after))
    case L.Kept{+earlier} <> +rest:
      +freed = L.join_next(header, bytes, after)
      same_neighbors(rest, L.Kept{earlier} <> freed, L.Kept{earlier} <> L.Used{bytes} <> after, {==},
        joining_next_adds_no_neighbors(header, bytes, after))
    case L.Free{+earlier} <> +rest:
      +freed = L.join_next(header, bytes, after)
      same_neighbors(rest, L.join_next(header, earlier, freed), L.Free{earlier} <> L.Used{bytes} <> after,
        a_join_starts_free(header, earlier, freed),
        Equal.trans(Nat, L.touching(L.join_next(header, earlier, freed)), L.touching(freed), L.touching(after),
          joining_next_adds_no_neighbors(header, earlier, freed),
          joining_next_adds_no_neighbors(header, bytes, after)))

def if_zero(n: Nat, zero: Nat, more: Nat) -> Nat:
  match n:
    case 0n: zero
    case 1n+_: more

law first_part_is_zero:
  for +a: Nat
  for +b: Nat
  for none: {Nat.add(a, b) == 0n : Nat}
  {a == 0n : Nat}

def first_part_is_zero(a, b, none):
  match a:
    case 0n: {==}
    case 1n+n: Equal.cong(Nat, Nat, x => if_zero(x, 0n, 1n+n), 1n+Nat.add(n, b), 0n, none)

law second_part_is_zero:
  for +a: Nat
  for +b: Nat
  for none: {Nat.add(a, b) == 0n : Nat}
  {b == 0n : Nat}

def second_part_is_zero(a, b, none):
  match a:
    case 0n: none
    case 1n+n: Equal.cong(Nat, Nat, x => if_zero(x, 0n, b), 1n+Nat.add(n, b), 0n, none)

law later_blocks_are_apart:
  for +before: List<&2, L.Block>
  for +after: List<&2, L.Block>
  for apart: {L.touching(L.whole(before, after)) == 0n : Nat}
  {L.touching(after) == 0n : Nat}

def later_blocks_are_apart(before, after, apart):
  match before:
    case Nil{}: apart
    case L.Used{+bytes} <> +rest: later_blocks_are_apart(rest, L.Used{bytes} <> after, apart)
    case L.Kept{+bytes} <> +rest: later_blocks_are_apart(rest, L.Kept{bytes} <> after, apart)
    case L.Free{+bytes} <> +rest:
      second_part_is_zero(L.starts_free(after), L.touching(after),
        later_blocks_are_apart(rest, L.Free{bytes} <> after, apart))

law blocks_past_the_first_are_apart:
  for +block: L.Block
  for +after: List<&2, L.Block>
  for apart: {L.touching(block <> after) == 0n : Nat}
  {L.touching(after) == 0n : Nat}

def blocks_past_the_first_are_apart(block, after, apart):
  match block:
    case L.Used{_}: apart
    case L.Kept{_}: apart
    case L.Free{_}: second_part_is_zero(L.starts_free(after), L.touching(after), apart)

# In a pool with no two free neighbors, later blocks that start alike and have
# none among themselves can stand in for the ones there.
law a_like_start_stays_apart:
  for +before: List<&2, L.Block>
  for +one: List<&2, L.Block>
  for +two: List<&2, L.Block>
  for +apart: {L.touching(L.whole(before, one)) == 0n : Nat}
  for +start: {L.starts_free(two) == L.starts_free(one) : Nat}
  for +none: {L.touching(two) == 0n : Nat}
  {L.touching(L.whole(before, two)) == 0n : Nat}

def a_like_start_stays_apart(before, one, two, apart, start, none):
  Equal.trans(Nat, L.touching(L.whole(before, two)), L.touching(L.whole(before, one)), 0n,
    same_neighbors(before, two, one, start,
      Equal.trans(Nat, L.touching(two), 0n, L.touching(one), none,
        Equal.sym(Nat, L.touching(one), 0n, later_blocks_are_apart(before, one, apart)))),
    apart)

# Later blocks that start with a used one can stand in for any.
law a_used_start_stays_apart:
  for +before: List<&2, L.Block>
  for +one: List<&2, L.Block>
  for +bytes: Nat
  for +after: List<&2, L.Block>
  for +apart: {L.touching(L.whole(before, one)) == 0n : Nat}
  for +none: {L.touching(after) == 0n : Nat}
  {L.touching(L.whole(before, L.Used{bytes} <> after)) == 0n : Nat}

def a_used_start_stays_apart(before, one, bytes, after, apart, none):
  match before:
    case Nil{}: none
    case L.Used{+earlier} <> +rest:
      a_like_start_stays_apart(rest, L.Used{earlier} <> one, L.Used{earlier} <> L.Used{bytes} <> after,
        apart, {==}, none)
    case L.Kept{+earlier} <> +rest:
      a_like_start_stays_apart(rest, L.Kept{earlier} <> one, L.Kept{earlier} <> L.Used{bytes} <> after,
        apart, {==}, none)
    case L.Free{+earlier} <> +rest:
      a_like_start_stays_apart(rest, L.Free{earlier} <> one, L.Free{earlier} <> L.Used{bytes} <> after,
        apart, {==}, none)

law cut_to_stays_apart:
  for +spare: L.Room
  for +header: Nat
  for +before: List<&2, L.Block>
  for +kept: Nat
  for +bytes: Nat
  for +block: L.Block
  for +after: List<&2, L.Block>
  for +apart: {L.touching(L.whole(before, block <> after)) == 0n : Nat}
  {L.touching(L.cut_to(spare, header, before, kept, bytes, after)) == 0n : Nat}

def cut_to_stays_apart(spare, header, before, kept, bytes, block, after, apart):
  match spare:
    case L.Short{}: a_used_start_stays_apart(before, block <> after, bytes, after, apart,
        blocks_past_the_first_are_apart(block, after, later_blocks_are_apart(before, block <> after, apart)))
    case L.Left{+rest}:
      Equal.trans(Nat, L.touching(L.release(header, L.Used{kept} <> before, rest, after)),
        L.touching(L.whole(before, L.Used{kept} <> L.Used{rest} <> after)), 0n,
        L.freeing_a_block_adds_no_free_neighbors(header, L.Used{kept} <> before, rest, after),
        a_used_start_stays_apart(before, block <> after, kept, L.Used{rest} <> after, apart,
          blocks_past_the_first_are_apart(block, after, later_blocks_are_apart(before, block <> after, apart))))

law lead_to_stays_apart:
  for +spare: L.Room
  for +before: List<&2, L.Block>
  for +ahead: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  for +apart: {L.touching(L.whole(before, L.Free{bytes} <> after)) == 0n : Nat}
  {L.touching(L.lead_to(spare, before, ahead, bytes, after)) == 0n : Nat}

def lead_to_stays_apart(spare, before, ahead, bytes, after, apart):
  match spare:
    case L.Short{}: apart
    case L.Left{+rest}:
      a_like_start_stays_apart(before, L.Free{bytes} <> after, L.Free{ahead} <> L.Used{rest} <> after, apart, {==},
        blocks_past_the_first_are_apart(L.Free{bytes}, after,
          later_blocks_are_apart(before, L.Free{bytes} <> after, apart)))

# The blocks past the ones a growing block takes.
def left(growth: L.Growth, after: List<&2, L.Block>) -> List<&2, L.Block>:
  match growth:
    case L.Stuck{}: after
    case L.Grown{_, _, rest}: rest

law taking_a_block_stays_apart:
  for +enough: Bool
  for +growth: L.Growth
  for +bytes: Nat
  for +after: List<&2, L.Block>
  for +rest: List<&2, L.Block>
  for +apart: {L.touching(after) == 0n : Nat}
  for +later: {L.touching(left(growth, rest)) == 0n : Nat}
  {L.touching(left(L.grown_or(enough, bytes, after, L.one_more(growth)), after)) == 0n : Nat}

def taking_a_block_stays_apart(enough, growth, bytes, after, rest, apart, later):
  match enough growth:
    case True{} _: apart
    case False{} L.Stuck{}: apart
    case False{} L.Grown{_, _, _}: later

law what_growing_leaves_is_apart:
  for +header: Nat
  for +size: Nat
  for +after: List<&2, L.Block>
  for +bytes: Nat
  for +apart: {L.touching(after) == 0n : Nat}
  {L.touching(left(L.grow(header, size, after, bytes), after)) == 0n : Nat}

def what_growing_leaves_is_apart(header, size, after, bytes, apart):
  match after:
    case Nil{}: taking_a_block_stays_apart(Nat.is_le(size, bytes), L.Stuck{}, bytes, Nil{}, Nil{}, apart, {==})
    case L.Used{+next} <> +rest:
      taking_a_block_stays_apart(Nat.is_le(size, bytes), L.Stuck{}, bytes, L.Used{next} <> rest, Nil{}, apart, {==})
    case L.Free{+next} <> +rest:
      +more = Nat.add(Nat.add(bytes, header), next)
      taking_a_block_stays_apart(Nat.is_le(size, bytes), L.grow(header, size, rest, more), bytes, L.Free{next} <> rest,
        rest, apart, what_growing_leaves_is_apart(header, size, rest, more,
          blocks_past_the_first_are_apart(L.Free{next}, rest, apart)))
    case L.Kept{+next} <> +rest:
      +more = Nat.add(Nat.add(bytes, header), next)
      taking_a_block_stays_apart(Nat.is_le(size, bytes), L.grow(header, size, rest, more), bytes, L.Kept{next} <> rest,
        rest, apart, what_growing_leaves_is_apart(header, size, rest, more, apart))

law a_resize_stays_apart:
  for +growth: L.Growth
  for +header: Nat
  for +before: List<&2, L.Block>
  for +size: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  for +apart: {L.touching(L.whole(before, L.Used{bytes} <> after)) == 0n : Nat}
  for +none: {L.touching(left(growth, after)) == 0n : Nat}
  {L.touching(L.resize_to(growth, header, before, size, bytes, after)) == 0n : Nat}

def a_resize_stays_apart(growth, header, before, size, bytes, after, apart, none):
  match growth:
    case L.Stuck{}: apart
    case L.Grown{_, +all, +rest}:
      cut_to_stays_apart(L.room(Nat.add(size, header), all), header, before, size, all, L.Used{all}, rest,
        a_used_start_stays_apart(before, L.Used{bytes} <> after, all, rest, apart, none))

law acting_stays_apart:
  for +header: Nat
  for +before: List<&2, L.Block>
  for +act: L.Act
  for +block: L.Block
  for +after: List<&2, L.Block>
  for +apart: {L.touching(L.whole(before, block <> after)) == 0n : Nat}
  {L.touching(L.act_on(header, before, act, block, after)) == 0n : Nat}

def acting_stays_apart(header, before, act, block, after, apart):
  match act block:
    case L.Cut{+kept} L.Free{+bytes}:
      cut_to_stays_apart(L.room(Nat.add(kept, header), bytes), header, before, kept, bytes, L.Free{bytes}, after, apart)
    case L.Cut{+kept} L.Used{+bytes}:
      cut_to_stays_apart(L.room(Nat.add(kept, header), bytes), header, before, kept, bytes, L.Used{bytes}, after, apart)
    case L.Lead{+ahead} L.Free{+bytes}:
      lead_to_stays_apart(L.room(Nat.add(ahead, header), bytes), before, ahead, bytes, after, apart)
    case L.Lead{_} L.Used{_}: apart
    case L.Resize{_} L.Free{_}: apart
    case L.Resize{+size} L.Used{+bytes}:
      a_resize_stays_apart(L.grow(header, size, after, bytes), header, before, size, bytes, after, apart,
        what_growing_leaves_is_apart(header, size, after, bytes, later_blocks_are_apart(before, L.Used{bytes} <> after, apart)))
    case L.Cut{_} L.Kept{_}: apart
    case L.Lead{_} L.Kept{_}: apart
    case L.Resize{_} L.Kept{_}: apart
    case L.Keep{} L.Free{_}: apart
    case L.Keep{} L.Kept{_}: apart
    case L.Reuse{} L.Free{_}: apart
    case L.Reuse{} L.Used{_}: apart
    case L.Join{} L.Free{_}: apart
    case L.Join{} L.Used{_}: apart
    case L.Keep{} L.Used{+bytes}:
      Equal.trans(Nat, L.touching(L.whole(before, L.Kept{bytes} <> after)),
        L.touching(L.whole(before, L.Used{bytes} <> after)), 0n,
        same_neighbors(before, L.Kept{bytes} <> after, L.Used{bytes} <> after, {==}, {==}), apart)
    case L.Reuse{} L.Kept{+bytes}:
      Equal.trans(Nat, L.touching(L.whole(before, L.Used{bytes} <> after)),
        L.touching(L.whole(before, L.Kept{bytes} <> after)), 0n,
        same_neighbors(before, L.Used{bytes} <> after, L.Kept{bytes} <> after, {==}, {==}), apart)
    case L.Join{} L.Kept{+bytes}:
      Equal.trans(Nat, L.touching(L.release(header, before, bytes, after)),
        L.touching(L.whole(before, L.Kept{bytes} <> after)), 0n,
        Equal.trans(Nat, L.touching(L.release(header, before, bytes, after)),
          L.touching(L.whole(before, L.Used{bytes} <> after)), L.touching(L.whole(before, L.Kept{bytes} <> after)),
          L.freeing_a_block_adds_no_free_neighbors(header, before, bytes, after),
          same_neighbors(before, L.Used{bytes} <> after, L.Kept{bytes} <> after, {==}, {==})), apart)

law acting_at_a_place_stays_apart:
  for +header: Nat
  for +after: List<&2, L.Block>
  for +before: List<&2, L.Block>
  for +at: Nat
  for +act: L.Act
  for +apart: {L.touching(L.whole(before, after)) == 0n : Nat}
  {L.touching(L.act_at(header, after, before, at, act)) == 0n : Nat}

def acting_at_a_place_stays_apart(header, after, before, at, act, apart):
  match after at:
    case Nil{} _: apart
    case +block <> +rest 0n: acting_stays_apart(header, before, act, block, rest, apart)
    case +block <> +rest 1n+n: acting_at_a_place_stays_apart(header, rest, block <> before, n, act, apart)

law either_way_stays_the_same:
  for +later: Nat
  for +here: List<&2, L.Block>
  for +onward: List<&2, L.Block>
  for +pairs: Nat
  for one: {L.touching(here) == pairs : Nat}
  for two: {L.touching(onward) == pairs : Nat}
  {L.touching(L.unless_last(later, here, onward)) == pairs : Nat}

def either_way_stays_the_same(later, here, onward, pairs, one, two):
  match later:
    case 0n: one
    case 1n+_: two

law picking_adds_no_neighbors:
  for +header: Nat
  for +after: List<&2, L.Block>
  for +before: List<&2, L.Block>
  for +pick: Nat
  {L.touching(L.free_pick(header, after, before, pick)) == L.touching(L.whole(before, after)) : Nat}

def picking_adds_no_neighbors(header, after, before, pick):
  match after pick:
    case Nil{} _: {==}
    case L.Free{+bytes} <> +rest 0n: picking_adds_no_neighbors(header, rest, L.Free{bytes} <> before, 0n)
    case L.Kept{+bytes} <> +rest 0n: picking_adds_no_neighbors(header, rest, L.Kept{bytes} <> before, 0n)
    case L.Free{+bytes} <> +rest 1n+n: picking_adds_no_neighbors(header, rest, L.Free{bytes} <> before, 1n+n)
    case L.Kept{+bytes} <> +rest 1n+n: picking_adds_no_neighbors(header, rest, L.Kept{bytes} <> before, 1n+n)
    case L.Used{+bytes} <> +rest 0n: L.freeing_a_block_adds_no_free_neighbors(header, before, bytes, rest)
    case L.Used{+bytes} <> +rest 1n+n:
      either_way_stays_the_same(L.count(L.in_use(rest)), L.release(header, before, bytes, rest),
        L.free_pick(header, rest, L.Used{bytes} <> before, n),
        L.touching(L.whole(before, L.Used{bytes} <> rest)),
        L.freeing_a_block_adds_no_free_neighbors(header, before, bytes, rest),
        picking_adds_no_neighbors(header, rest, L.Used{bytes} <> before, n))

law a_step_stays_apart:
  for +header: Nat
  for +change: L.Step
  for +pool: List<&2, L.Block>
  for +apart: {L.touching(pool) == 0n : Nat}
  {L.touching(L.step(header, change, pool)) == 0n : Nat}

def a_step_stays_apart(header, change, pool, apart):
  match change:
    case L.At{+place, +act}: acting_at_a_place_stays_apart(header, pool, Nil{}, place, act, apart)
    case L.Release{+pick}:
      Equal.trans(Nat, L.touching(L.free_pick(header, pool, Nil{}, pick)), L.touching(pool), 0n,
        picking_adds_no_neighbors(header, pool, Nil{}, pick), apart)

def L.no_history_leaves_two_free_neighbors(header, steps, pool, apart):
  match steps:
    case Nil{}: apart
    case +change <> +rest:
      L.no_history_leaves_two_free_neighbors(header, rest, L.step(header, change, pool),
        a_step_stays_apart(header, change, pool, apart))

def used(pool: List<&2, L.Block>) -> Nat:
  L.count(L.in_use(pool))

law use_adds_up:
  for +before: List<&2, L.Block>
  for +after: List<&2, L.Block>
  {used(L.whole(before, after)) == Nat.add(used(before), used(after)) : Nat}

def use_adds_up(before, after):
  match before:
    case Nil{}: {==}
    case L.Free{+bytes} <> +rest: use_adds_up(rest, L.Free{bytes} <> after)
    case L.Kept{+bytes} <> +rest: use_adds_up(rest, L.Kept{bytes} <> after)
    case L.Used{+bytes} <> +rest:
      Equal.trans(Nat, used(L.whole(rest, L.Used{bytes} <> after)), Nat.add(used(rest), 1n+used(after)),
        1n+Nat.add(used(rest), used(after)),
        use_adds_up(rest, L.Used{bytes} <> after), add_after(used(rest), used(after)))

law a_free_counts_one_less:
  for +header: Nat
  for +before: List<&2, L.Block>
  for +bytes: Nat
  for +after: List<&2, L.Block>
  {used(L.release(header, before, bytes, after)) == Nat.add(used(before), used(after)) : Nat}

def a_free_counts_one_less(header, before, bytes, after):
  Equal.trans(Nat, used(L.release(header, before, bytes, after)), used(L.whole(before, after)),
    Nat.add(used(before), used(after)),
    Equal.cong(List<&2, Nat>, Nat, x => L.count(x), L.in_use(L.release(header, before, bytes, after)),
      L.in_use(L.whole(before, after)), L.freeing_a_block_changes_no_other_used_block(header, before, bytes, after)),
    use_adds_up(before, after))

def less_one(n: Nat) -> Nat:
  match n:
    case 0n: 0n
    case 1n+rest: rest

# A pick frees one block unless none is in use.
law a_pick_counts_one_less:
  for +header: Nat
  for +after: List<&2, L.Block>
  for +before: List<&2, L.Block>
  for +pick: Nat
  {used(L.free_pick(header, after, before, pick)) == Nat.add(used(before), less_one(used(after))) : Nat}

law either_way_counts_one_less:
  for +later: Nat
  for +here: List<&2, L.Block>
  for +onward: List<&2, L.Block>
  for +earlier: Nat
  for one: {used(here) == Nat.add(earlier, later) : Nat}
  for two: {used(onward) == 1n+Nat.add(earlier, less_one(later)) : Nat}
  {used(L.unless_last(later, here, onward)) == Nat.add(earlier, later) : Nat}

def either_way_counts_one_less(later, here, onward, earlier, one, two):
  match later:
    case 0n: one
    case 1n+n:
      Equal.trans(Nat, used(onward), 1n+Nat.add(earlier, n), Nat.add(earlier, 1n+n), two,
        Equal.sym(Nat, Nat.add(earlier, 1n+n), 1n+Nat.add(earlier, n), add_after(earlier, n)))

def a_pick_counts_one_less(header, after, before, pick):
  match after pick:
    case Nil{} _: use_adds_up(before, Nil{})
    case L.Free{+bytes} <> +rest 0n: a_pick_counts_one_less(header, rest, L.Free{bytes} <> before, 0n)
    case L.Kept{+bytes} <> +rest 0n: a_pick_counts_one_less(header, rest, L.Kept{bytes} <> before, 0n)
    case L.Free{+bytes} <> +rest 1n+n: a_pick_counts_one_less(header, rest, L.Free{bytes} <> before, 1n+n)
    case L.Kept{+bytes} <> +rest 1n+n: a_pick_counts_one_less(header, rest, L.Kept{bytes} <> before, 1n+n)
    case L.Used{+bytes} <> +rest 0n: a_free_counts_one_less(header, before, bytes, rest)
    case L.Used{+bytes} <> +rest 1n+n:
      either_way_counts_one_less(used(rest), L.release(header, before, bytes, rest),
        L.free_pick(header, rest, L.Used{bytes} <> before, n), used(before),
        a_free_counts_one_less(header, before, bytes, rest),
        a_pick_counts_one_less(header, rest, L.Used{bytes} <> before, n))

law sizes_agree:
  for +header: Nat
  for +one: Nat
  for +two: Nat
  for same: {Nat.add(Nat.add(header, one), 0n) == Nat.add(Nat.add(header, two), 0n) : Nat}
  {one == two : Nat}

law nothing_more:
  for +a: Nat
  {Nat.add(a, 0n) == a : Nat}

def nothing_more(a):
  match a:
    case 0n: {==}
    case 1n+n: Equal.cong(Nat, Nat, x => 1n+x, Nat.add(n, 0n), n, nothing_more(n))

def sizes_agree(header, one, two, same):
  match header:
    case 0n:
      Equal.trans(Nat, one, Nat.add(one, 0n), two,
        Equal.sym(Nat, Nat.add(one, 0n), one, nothing_more(one)),
        Equal.trans(Nat, Nat.add(one, 0n), Nat.add(two, 0n), two, same, nothing_more(two)))
    case 1n+n:
      sizes_agree(n, one, two,
        Equal.cong(Nat, Nat, x => less_one(x),
          1n+Nat.add(Nat.add(n, one), 0n), 1n+Nat.add(Nat.add(n, two), 0n), same))

def pool_if_zero(n: Nat, zero: List<&2, L.Block>, more: List<&2, L.Block>) -> List<&2, L.Block>:
  match n:
    case 0n: zero
    case 1n+_: more

law some_is_not_none:
  for +n: Nat
  for +one: List<&2, L.Block>
  for +two: List<&2, L.Block>
  for wrong: {1n+n == 0n : Nat}
  {one == two : List<&2, L.Block>}

def some_is_not_none(n, one, two, wrong):
  Equal.cong(Nat, List<&2, L.Block>, x => pool_if_zero(x, two, one), 1n+n, 0n, wrong)

def L.what_is_cut_off_a_free_block_has_no_free_block_after_it(header, before, bytes, rest, after, apart):
  match after:
    case Nil{}: {==}
    case L.Used{_} <> _: {==}
    case L.Kept{_} <> _: {==}
    case L.Free{+next} <> +more:
      some_is_not_none(L.touching(L.Free{next} <> more),
        L.join_next(header, rest, L.Free{next} <> more), L.Free{rest} <> L.Free{next} <> more,
        later_blocks_are_apart(before, L.Free{bytes} <> L.Free{next} <> more, apart))

law an_unused_pool_is_one_block:
  for +header: Nat
  for +bytes: Nat
  for +pool: List<&2, L.Block>
  for +unused: {used(pool) == 0n : Nat}
  for +none: {L.kept(pool) == 0n : Nat}
  for +apart: {L.touching(pool) == 0n : Nat}
  for +same: {L.total(1n+header, pool) == L.total(1n+header, L.fresh(bytes)) : Nat}
  {pool == L.fresh(bytes) : List<&2, L.Block>}

def an_unused_pool_is_one_block(header, bytes, pool, unused, none, apart, same):
  match pool:
    case Nil{}:
      some_is_not_none(Nat.add(Nat.add(header, bytes), 0n), Nil{}, L.fresh(bytes),
        Equal.sym(Nat, 0n, 1n+Nat.add(Nat.add(header, bytes), 0n), same))
    case L.Used{+first} <> +rest: some_is_not_none(used(rest), L.Used{first} <> rest, L.fresh(bytes), unused)
    case L.Kept{+first} <> +rest: some_is_not_none(L.kept(rest), L.Kept{first} <> rest, L.fresh(bytes), none)
    case L.Free{+first} <> Nil{}:
      Equal.cong(Nat, List<&2, L.Block>, x => L.fresh(x), first, bytes, sizes_agree(1n+header, first, bytes, same))
    case L.Free{+first} <> L.Free{+second} <> +rest:
      some_is_not_none(L.touching(L.Free{second} <> rest), L.Free{first} <> L.Free{second} <> rest, L.fresh(bytes),
        apart)
    case L.Free{+first} <> L.Used{+second} <> +rest:
      some_is_not_none(used(rest), L.Free{first} <> L.Used{second} <> rest, L.fresh(bytes), unused)
    case L.Free{+first} <> L.Kept{+second} <> +rest:
      some_is_not_none(L.kept(rest), L.Free{first} <> L.Kept{second} <> rest, L.fresh(bytes), none)

law draining_leaves_one_block:
  for +header: Nat
  for +bytes: Nat
  for +picks: List<&2, Nat>
  for +pool: List<&2, L.Block>
  for +every: {used(pool) == L.count(picks) : Nat}
  for +same: {L.total(1n+header, pool) == L.total(1n+header, L.fresh(bytes)) : Nat}
  {L.joined(1n+header, L.drain(1n+header, picks, pool)) == L.fresh(bytes) : List<&2, L.Block>}

def draining_leaves_one_block(header, bytes, picks, pool, every, same):
  match picks:
    case Nil{}:
      +after = L.joined(1n+header, pool)
      an_unused_pool_is_one_block(header, bytes, after,
        Equal.trans(Nat, used(after), used(pool), 0n,
          Equal.cong(List<&2, Nat>, Nat, x => L.count(x), L.in_use(after), L.in_use(pool),
            L.joining_changes_no_block_in_use(1n+header, pool)), every),
        L.joining_leaves_nothing_kept(1n+header, pool), L.joining_leaves_no_free_neighbors(1n+header, pool),
        Equal.trans(Nat, L.total(1n+header, after), L.total(1n+header, pool), L.total(1n+header, L.fresh(bytes)),
          L.joining_keeps_every_byte(1n+header, pool), same))
    case +pick <> +rest:
      +next = L.free_pick(1n+header, pool, Nil{}, pick)
      draining_leaves_one_block(header, bytes, rest, next,
        Equal.trans(Nat, used(next), less_one(used(pool)), L.count(rest),
          a_pick_counts_one_less(1n+header, pool, Nil{}, pick),
          Equal.cong(Nat, Nat, x => less_one(x), used(pool), 1n+L.count(rest), every)),
        Equal.trans(Nat, L.total(1n+header, next), L.total(1n+header, pool), L.total(1n+header, L.fresh(bytes)),
          picking_keeps_every_byte(1n+header, pool, Nil{}, pick), same))

def L.a_pool_with_every_block_freed_is_the_pool_it_began_as(header, bytes, steps, picks, every):
  draining_leaves_one_block(header, bytes, picks, L.run(1n+header, steps, L.fresh(bytes)), every,
    L.every_history_keeps_every_byte(1n+header, steps, L.fresh(bytes)))

def L.a_kept_block_is_no_free_neighbor(): {==}

def L.a_pool_serves_two_blocks_and_comes_back(): {==}

law nothing_fits:
  for +b: Nat
  {Nat.is_le(0n, b) == True{} : Bool}

def nothing_fits(b):
  match b:
    case 0n: {==}
    case 1n+_: {==}

def L.a_block_of_the_rounded_size_or_more_is_found(less, request, extra):
  Cost.a_larger_size_has_no_lower_class(Nat.add(request, less), extra, less, less)

# One whole width further is one class further.
law a_width_is_one_class:
  for +left: Nat
  for +bytes: Nat
  for +less: Nat
  {L.class_from(Nat.add(left, 1n+bytes), less, left) == 1n+L.class_from(bytes, less, less) : Nat}

def a_width_is_one_class(left, bytes, less):
  match left:
    case 0n: {==}
    case 1n+l: a_width_is_one_class(l, bytes, less)

law sum_commutes:
  for +a: Nat
  for +b: Nat
  {Nat.add(a, b) == Nat.add(b, a) : Nat}

def sum_commutes(a, b):
  match a:
    case 0n: Equal.sym(Nat, Nat.add(b, 0n), b, nothing_more(b))
    case 1n+n:
      Equal.trans(Nat, 1n+Nat.add(n, b), 1n+Nat.add(b, n), Nat.add(b, 1n+n),
        Equal.cong(Nat, Nat, x => 1n+x, Nat.add(n, b), Nat.add(b, n), sum_commutes(n, b)),
        Equal.sym(Nat, Nat.add(b, 1n+n), 1n+Nat.add(b, n), add_after(b, n)))

law not_both_ways:
  for +a: Nat
  for +b: Nat
  for fits: {Nat.is_le(a, b) == True{} : Bool}
  {Nat.is_le(1n+b, a) == False{} : Bool}

def not_both_ways(a, b, fits):
  match a b:
    case 0n _: {==}
    case 1n+x 0n: Equal.sym(Bool, False{}, Nat.is_le(1n, 1n+x), Equal.trans(Bool, False{}, True{}, Nat.is_le(1n, 1n+x),
      fits, Equal.sym(Bool, Nat.is_le(1n, 1n+x), True{}, nothing_fits(x))))
    case 1n+x 1n+y: not_both_ways(x, y, fits)

law a_smaller_block_is_in_a_lower_class:
  for +less: Nat
  for +block: Nat
  for +gap: Nat
  {Nat.is_le(L.class(Nat.add(Nat.add(block, 1n+gap), less), less), L.class(block, less)) == False{} : Bool}

def a_smaller_block_is_in_a_lower_class(less, block, gap):
  +request = Nat.add(block, 1n+gap)
  +more = Nat.add(block, gap)
  +above : Nat = 1n+L.class(more, less)
  Equal.trans(Bool,
    Nat.is_le(L.class(Nat.add(request, less), less), L.class(block, less)),
    Nat.is_le(above, L.class(block, less)), False{},
    Equal.cong(Nat, Bool, x => Nat.is_le(x, L.class(block, less)), L.class(Nat.add(request, less), less), above,
      Equal.trans(Nat, L.class(Nat.add(request, less), less), L.class(Nat.add(less, 1n+more), less), above,
        Equal.cong(Nat, Nat, x => L.class(x, less), Nat.add(request, less), Nat.add(less, 1n+more),
          Equal.trans(Nat, Nat.add(request, less), Nat.add(less, request), Nat.add(less, 1n+more),
            sum_commutes(request, less),
            Equal.cong(Nat, Nat, x => Nat.add(less, x), request, 1n+more, add_after(block, gap)))),
        a_width_is_one_class(less, more, less))),
    not_both_ways(L.class(block, less), L.class(more, less), Cost.a_larger_size_has_no_lower_class(block, gap, less, less)))

# `both` is what the request and the block have in common so far.
law found_is_enough:
  for +less: Nat
  for +request: Nat
  for +block: Nat
  for +both: Nat
  for found: {Nat.is_le(L.class(Nat.add(Nat.add(both, request), less), less), L.class(Nat.add(both, block), less)) ==
    True{} : Bool}
  {Nat.is_le(request, block) == True{} : Bool}

def found_is_enough(less, request, block, both, found):
  match request block:
    case 0n +b: nothing_fits(b)
    case 1n+r 0n:
      Equal.trans(Bool, False{}, Nat.is_le(L.class(Nat.add(Nat.add(both, 1n+r), less), less), L.class(both, less)),
        True{},
        Equal.sym(Bool, Nat.is_le(L.class(Nat.add(Nat.add(both, 1n+r), less), less), L.class(both, less)), False{},
          a_smaller_block_is_in_a_lower_class(less, both, r)),
        Equal.trans(Bool,
          Nat.is_le(L.class(Nat.add(Nat.add(both, 1n+r), less), less), L.class(both, less)),
          Nat.is_le(L.class(Nat.add(Nat.add(both, 1n+r), less), less), L.class(Nat.add(both, 0n), less)), True{},
          Equal.cong(Nat, Bool, x => Nat.is_le(L.class(Nat.add(Nat.add(both, 1n+r), less), less), L.class(x, less)),
            both, Nat.add(both, 0n), Equal.sym(Nat, Nat.add(both, 0n), both, nothing_more(both))),
          found))
    case 1n+r 1n+b:
      found_is_enough(less, r, b, 1n+both, Equal.trans(Bool,
          Nat.is_le(L.class(Nat.add(1n+Nat.add(both, r), less), less), L.class(1n+Nat.add(both, b), less)),
          Nat.is_le(L.class(Nat.add(Nat.add(both, 1n+r), less), less), L.class(1n+Nat.add(both, b), less)), True{},
          Equal.cong(Nat, Bool,
            x => Nat.is_le(L.class(Nat.add(x, less), less), L.class(1n+Nat.add(both, b), less)),
            1n+Nat.add(both, r), Nat.add(both, 1n+r),
            Equal.sym(Nat, Nat.add(both, 1n+r), 1n+Nat.add(both, r), add_after(both, r))),
          Equal.trans(Bool,
            Nat.is_le(L.class(Nat.add(Nat.add(both, 1n+r), less), less), L.class(1n+Nat.add(both, b), less)),
            Nat.is_le(L.class(Nat.add(Nat.add(both, 1n+r), less), less), L.class(Nat.add(both, 1n+b), less)), True{},
            Equal.cong(Nat, Bool,
              x => Nat.is_le(L.class(Nat.add(Nat.add(both, 1n+r), less), less), L.class(x, less)),
              1n+Nat.add(both, b), Nat.add(both, 1n+b),
              Equal.sym(Nat, Nat.add(both, 1n+b), 1n+Nat.add(both, b), add_after(both, b))),
            found)))

def L.every_block_in_the_class_searched_or_above_is_large_enough(less, request, block, found):
  found_is_enough(less, request, block, 0n, found)
