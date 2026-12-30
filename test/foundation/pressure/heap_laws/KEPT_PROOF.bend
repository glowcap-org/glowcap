import Base
import ./LAWS.bend as L
import ./ORDER.bend as O

law a_join_spans_the_free_block:
  for +header: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  {L.total(header, L.join_next(header, bytes, after)) == Nat.add(Nat.add(header, bytes), L.total(header, after)) : Nat}

def a_join_spans_the_free_block(header, bytes, after):
  match after:
    case Nil{}: {==}
    case L.Used{_} <> _: {==}
    case L.Kept{_} <> _: {==}
    case L.Free{+next} <> +rest:
      +tail = L.total(header, rest)
      +inner = Nat.add(header, Nat.add(next, tail))
      Equal.trans(Nat, Nat.add(Nat.add(header, Nat.add(Nat.add(bytes, header), next)), tail),
        Nat.add(header, Nat.add(bytes, inner)),
        Nat.add(Nat.add(header, bytes), Nat.add(Nat.add(header, next), tail)),
        Equal.trans(Nat, Nat.add(Nat.add(header, Nat.add(Nat.add(bytes, header), next)), tail),
          Nat.add(header, Nat.add(Nat.add(Nat.add(bytes, header), next), tail)), Nat.add(header, Nat.add(bytes, inner)),
          O.sum_associates(header, Nat.add(Nat.add(bytes, header), next), tail),
          Equal.cong(Nat, Nat, x => Nat.add(header, x), Nat.add(Nat.add(Nat.add(bytes, header), next), tail),
            Nat.add(bytes, inner),
            Equal.trans(Nat, Nat.add(Nat.add(Nat.add(bytes, header), next), tail),
              Nat.add(Nat.add(bytes, header), Nat.add(next, tail)), Nat.add(bytes, inner),
              O.sum_associates(Nat.add(bytes, header), next, tail),
              O.sum_associates(bytes, header, Nat.add(next, tail))))),
        Equal.sym(Nat, Nat.add(Nat.add(header, bytes), Nat.add(Nat.add(header, next), tail)),
          Nat.add(header, Nat.add(bytes, inner)),
          Equal.trans(Nat, Nat.add(Nat.add(header, bytes), Nat.add(Nat.add(header, next), tail)),
            Nat.add(Nat.add(header, bytes), inner), Nat.add(header, Nat.add(bytes, inner)),
            Equal.cong(Nat, Nat, x => Nat.add(Nat.add(header, bytes), x), Nat.add(Nat.add(header, next), tail), inner,
              O.sum_associates(header, next, tail)),
            O.sum_associates(header, bytes, inner))))

law a_free_start_spans_the_same:
  for +header: Nat
  for +bytes: Nat
  for +one: List<&2, L.Block>
  for +two: List<&2, L.Block>
  for +same: {L.total(header, one) == L.total(header, two) : Nat}
  {L.total(header, L.join_next(header, bytes, one)) == Nat.add(Nat.add(header, bytes), L.total(header, two)) : Nat}

def a_free_start_spans_the_same(header, bytes, one, two, same):
  Equal.trans(Nat, L.total(header, L.join_next(header, bytes, one)), Nat.add(Nat.add(header, bytes), L.total(header, one)),
    Nat.add(Nat.add(header, bytes), L.total(header, two)), a_join_spans_the_free_block(header, bytes, one),
    Equal.cong(Nat, Nat, x => Nat.add(Nat.add(header, bytes), x), L.total(header, one), L.total(header, two), same))

def L.joining_keeps_every_byte(header, pool):
  match pool:
    case Nil{}: {==}
    case L.Free{+bytes} <> +rest:
      a_free_start_spans_the_same(header, bytes, L.joined(header, rest), rest, L.joining_keeps_every_byte(header, rest))
    case L.Kept{+bytes} <> +rest:
      a_free_start_spans_the_same(header, bytes, L.joined(header, rest), rest, L.joining_keeps_every_byte(header, rest))
    case L.Used{+bytes} <> +rest:
      Equal.cong(Nat, Nat, x => Nat.add(Nat.add(header, bytes), x), L.total(header, L.joined(header, rest)),
        L.total(header, rest), L.joining_keeps_every_byte(header, rest))

law a_join_uses_nothing:
  for +header: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  {L.in_use(L.join_next(header, bytes, after)) == L.in_use(after) : List<&2, Nat>}

def a_join_uses_nothing(header, bytes, after):
  match after:
    case Nil{}: {==}
    case L.Free{_} <> _: {==}
    case L.Used{_} <> _: {==}
    case L.Kept{_} <> _: {==}

def L.joining_changes_no_block_in_use(header, pool):
  match pool:
    case Nil{}: {==}
    case L.Free{+bytes} <> +rest:
      Equal.trans(List<&2, Nat>, L.in_use(L.join_next(header, bytes, L.joined(header, rest))),
        L.in_use(L.joined(header, rest)), L.in_use(rest), a_join_uses_nothing(header, bytes, L.joined(header, rest)),
        L.joining_changes_no_block_in_use(header, rest))
    case L.Kept{+bytes} <> +rest:
      Equal.trans(List<&2, Nat>, L.in_use(L.join_next(header, bytes, L.joined(header, rest))),
        L.in_use(L.joined(header, rest)), L.in_use(rest), a_join_uses_nothing(header, bytes, L.joined(header, rest)),
        L.joining_changes_no_block_in_use(header, rest))
    case L.Used{+bytes} <> +rest:
      Equal.cong(List<&2, Nat>, List<&2, Nat>, x => bytes <> x, L.in_use(L.joined(header, rest)), L.in_use(rest),
        L.joining_changes_no_block_in_use(header, rest))

law a_join_keeps_nothing:
  for +header: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  {L.kept(L.join_next(header, bytes, after)) == L.kept(after) : Nat}

def a_join_keeps_nothing(header, bytes, after):
  match after:
    case Nil{}: {==}
    case L.Free{_} <> _: {==}
    case L.Used{_} <> _: {==}
    case L.Kept{_} <> _: {==}

def L.joining_leaves_nothing_kept(header, pool):
  match pool:
    case Nil{}: {==}
    case L.Used{_} <> +rest: L.joining_leaves_nothing_kept(header, rest)
    case L.Free{+bytes} <> +rest:
      Equal.trans(Nat, L.kept(L.join_next(header, bytes, L.joined(header, rest))), L.kept(L.joined(header, rest)), 0n,
        a_join_keeps_nothing(header, bytes, L.joined(header, rest)), L.joining_leaves_nothing_kept(header, rest))
    case L.Kept{+bytes} <> +rest:
      Equal.trans(Nat, L.kept(L.join_next(header, bytes, L.joined(header, rest))), L.kept(L.joined(header, rest)), 0n,
        a_join_keeps_nothing(header, bytes, L.joined(header, rest)), L.joining_leaves_nothing_kept(header, rest))

law a_join_has_no_free_neighbors:
  for +header: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  {L.touching(L.join_next(header, bytes, after)) == L.touching(after) : Nat}

def a_join_has_no_free_neighbors(header, bytes, after):
  match after:
    case Nil{}: {==}
    case L.Free{_} <> _: {==}
    case L.Used{_} <> _: {==}
    case L.Kept{_} <> _: {==}

def L.joining_leaves_no_free_neighbors(header, pool):
  match pool:
    case Nil{}: {==}
    case L.Used{_} <> +rest: L.joining_leaves_no_free_neighbors(header, rest)
    case L.Free{+bytes} <> +rest:
      Equal.trans(Nat, L.touching(L.join_next(header, bytes, L.joined(header, rest))), L.touching(L.joined(header, rest)),
        0n, a_join_has_no_free_neighbors(header, bytes, L.joined(header, rest)),
        L.joining_leaves_no_free_neighbors(header, rest))
    case L.Kept{+bytes} <> +rest:
      Equal.trans(Nat, L.touching(L.join_next(header, bytes, L.joined(header, rest))), L.touching(L.joined(header, rest)),
        0n, a_join_has_no_free_neighbors(header, bytes, L.joined(header, rest)),
        L.joining_leaves_no_free_neighbors(header, rest))

# Joining three free blocks from either end gives one of the same size.
law joins_associate:
  for +header: Nat
  for +one: Nat
  for +two: Nat
  for +after: List<&2, L.Block>
  {L.join_next(header, Nat.add(Nat.add(one, header), two), after) ==
    L.join_next(header, one, L.join_next(header, two, after)) : List<&2, L.Block>}

def joins_associate(header, one, two, after):
  match after:
    case Nil{}: {==}
    case L.Used{_} <> _: {==}
    case L.Kept{_} <> _: {==}
    case L.Free{+next} <> +rest:
      +start = Nat.add(one, header)
      Equal.cong(Nat, List<&2, L.Block>, x => L.Free{x} <> rest, Nat.add(Nat.add(Nat.add(start, two), header), next),
        Nat.add(start, Nat.add(Nat.add(two, header), next)),
        Equal.trans(Nat, Nat.add(Nat.add(Nat.add(start, two), header), next),
          Nat.add(Nat.add(start, Nat.add(two, header)), next), Nat.add(start, Nat.add(Nat.add(two, header), next)),
          Equal.cong(Nat, Nat, x => Nat.add(x, next), Nat.add(Nat.add(start, two), header),
            Nat.add(start, Nat.add(two, header)), O.sum_associates(start, two, header)),
          O.sum_associates(start, Nat.add(two, header), next)))

law a_join_ends_as_the_free_block_would:
  for +header: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  {L.joined(header, L.join_next(header, bytes, after)) == L.join_next(header, bytes, L.joined(header, after)) :
    List<&2, L.Block>}

def a_join_ends_as_the_free_block_would(header, bytes, after):
  match after:
    case Nil{}: {==}
    case L.Used{_} <> _: {==}
    case L.Kept{_} <> _: {==}
    case L.Free{+next} <> +rest: joins_associate(header, bytes, next, L.joined(header, rest))

law earlier_blocks_end_the_same:
  for +header: Nat
  for +before: List<&2, L.Block>
  for +one: List<&2, L.Block>
  for +two: List<&2, L.Block>
  for +same: {L.joined(header, one) == L.joined(header, two) : List<&2, L.Block>}
  {L.joined(header, L.whole(before, one)) == L.joined(header, L.whole(before, two)) : List<&2, L.Block>}

def earlier_blocks_end_the_same(header, before, one, two, same):
  match before:
    case Nil{}: same
    case L.Free{+bytes} <> +rest:
      earlier_blocks_end_the_same(header, rest, L.Free{bytes} <> one, L.Free{bytes} <> two,
        Equal.cong(List<&2, L.Block>, List<&2, L.Block>, x => L.join_next(header, bytes, x), L.joined(header, one),
          L.joined(header, two), same))
    case L.Kept{+bytes} <> +rest:
      earlier_blocks_end_the_same(header, rest, L.Kept{bytes} <> one, L.Kept{bytes} <> two,
        Equal.cong(List<&2, L.Block>, List<&2, L.Block>, x => L.join_next(header, bytes, x), L.joined(header, one),
          L.joined(header, two), same))
    case L.Used{+bytes} <> +rest:
      earlier_blocks_end_the_same(header, rest, L.Used{bytes} <> one, L.Used{bytes} <> two,
        Equal.cong(List<&2, L.Block>, List<&2, L.Block>, x => L.Used{bytes} <> x, L.joined(header, one),
          L.joined(header, two), same))

def L.joining_one_block_first_ends_the_same(header, before, bytes, after):
  match before:
    case Nil{}: a_join_ends_as_the_free_block_would(header, bytes, after)
    case L.Used{+earlier} <> +rest:
      earlier_blocks_end_the_same(header, L.Used{earlier} <> rest, L.join_next(header, bytes, after),
        L.Kept{bytes} <> after, a_join_ends_as_the_free_block_would(header, bytes, after))
    case L.Kept{+earlier} <> +rest:
      earlier_blocks_end_the_same(header, L.Kept{earlier} <> rest, L.join_next(header, bytes, after),
        L.Kept{bytes} <> after, a_join_ends_as_the_free_block_would(header, bytes, after))
    case L.Free{+earlier} <> +rest:
      +freed = L.join_next(header, bytes, after)
      earlier_blocks_end_the_same(header, rest, L.join_next(header, earlier, freed),
        L.Free{earlier} <> L.Kept{bytes} <> after,
        Equal.trans(List<&2, L.Block>, L.joined(header, L.join_next(header, earlier, freed)),
          L.join_next(header, earlier, L.joined(header, freed)),
          L.join_next(header, earlier, L.join_next(header, bytes, L.joined(header, after))),
          a_join_ends_as_the_free_block_would(header, earlier, freed),
          Equal.cong(List<&2, L.Block>, List<&2, L.Block>, x => L.join_next(header, earlier, x), L.joined(header, freed),
            L.join_next(header, bytes, L.joined(header, after)),
            a_join_ends_as_the_free_block_would(header, bytes, after))))

def if_none(n: Nat, none: List<&2, L.Block>, some: List<&2, L.Block>) -> List<&2, L.Block>:
  match n:
    case 0n: none
    case 1n+_: some

law one_is_not_none:
  for +n: Nat
  for +one: List<&2, L.Block>
  for +two: List<&2, L.Block>
  for wrong: {1n+n == 0n : Nat}
  {one == two : List<&2, L.Block>}

def one_is_not_none(n, one, two, wrong):
  Equal.cong(Nat, List<&2, L.Block>, x => if_none(x, two, one), 1n+n, 0n, wrong)

def L.joining_with_nothing_kept_changes_nothing(header, pool, none, apart):
  match pool:
    case Nil{}: {==}
    case L.Kept{+bytes} <> +rest:
      one_is_not_none(L.kept(rest), L.joined(header, L.Kept{bytes} <> rest), L.Kept{bytes} <> rest, none)
    case L.Used{+bytes} <> +rest:
      Equal.cong(List<&2, L.Block>, List<&2, L.Block>, x => L.Used{bytes} <> x, L.joined(header, rest), rest,
        L.joining_with_nothing_kept_changes_nothing(header, rest, none, apart))
    case L.Free{+bytes} <> Nil{}: {==}
    case L.Free{+bytes} <> L.Free{+next} <> +rest:
      one_is_not_none(L.touching(L.Free{next} <> rest), L.joined(header, L.Free{bytes} <> L.Free{next} <> rest),
        L.Free{bytes} <> L.Free{next} <> rest, apart)
    case L.Free{+bytes} <> L.Kept{+next} <> +rest:
      one_is_not_none(L.kept(rest), L.joined(header, L.Free{bytes} <> L.Kept{next} <> rest),
        L.Free{bytes} <> L.Kept{next} <> rest, none)
    case L.Free{+bytes} <> L.Used{+next} <> +rest:
      Equal.cong(List<&2, L.Block>, List<&2, L.Block>, x => L.Free{bytes} <> L.Used{next} <> x, L.joined(header, rest),
        rest, L.joining_with_nothing_kept_changes_nothing(header, rest, none, apart))

# A free at a place past the earlier blocks is a free among the later ones.
law a_free_reaches_its_place:
  for +header: Nat
  for +before: List<&2, L.Block>
  for +after: List<&2, L.Block>
  for +at: Nat
  for +keeps: Bool
  {L.free_at(header, L.whole(before, after), Nil{}, Nat.add(L.length(before), at), keeps) ==
    L.free_at(header, after, before, at, keeps) : L.Checked}

def a_free_reaches_its_place(header, before, after, at, keeps):
  match before:
    case Nil{}: {==}
    case +block <> +rest:
      %O.add_after(L.length(rest), at) : {
        L.free_at(header, L.whole(rest, block <> after), Nil{}, _, keeps) ==
          L.free_at(header, after, block <> rest, at, keeps) : L.Checked}
      a_free_reaches_its_place(header, rest, block <> after, 1n+at, keeps)

law a_free_at_the_first_later_block:
  for +header: Nat
  for +before: List<&2, L.Block>
  for +after: List<&2, L.Block>
  for +keeps: Bool
  {L.free_at(header, L.whole(before, after), Nil{}, L.length(before), keeps) ==
    L.free_at(header, after, before, 0n, keeps) : L.Checked}

def a_free_at_the_first_later_block(header, before, after, keeps):
  %O.nothing_more(L.length(before)) : {
    L.free_at(header, L.whole(before, after), Nil{}, _, keeps) == L.free_at(header, after, before, 0n, keeps) : L.Checked}
  a_free_reaches_its_place(header, before, after, 0n, keeps)

def L.a_block_in_use_can_be_kept(header, before, bytes, after):
  a_free_at_the_first_later_block(header, before, L.Used{bytes} <> after, True{})

def L.a_kept_block_freed_again_is_refused(header, before, bytes, after, keeps):
  +pool = L.whole(before, L.Used{bytes} <> after)
  +then = L.whole(before, L.Kept{bytes} <> after)
  +at = L.length(before)
  Equal.trans(L.Checked, L.free_again(header, L.free_at(header, pool, Nil{}, at, True{}), at, keeps),
    L.free_at(header, then, Nil{}, at, keeps), L.Stopped{},
    Equal.cong(L.Checked, L.Checked, x => L.free_again(header, x, at, keeps), L.free_at(header, pool, Nil{}, at, True{}),
      L.Freed{then}, L.a_block_in_use_can_be_kept(header, before, bytes, after)),
    a_free_at_the_first_later_block(header, before, L.Kept{bytes} <> after, keeps))

law an_act_reaches_its_place:
  for +header: Nat
  for +before: List<&2, L.Block>
  for +after: List<&2, L.Block>
  for +at: Nat
  for +act: L.Act
  {L.act_at(header, L.whole(before, after), Nil{}, Nat.add(L.length(before), at), act) ==
    L.act_at(header, after, before, at, act) : List<&2, L.Block>}

def an_act_reaches_its_place(header, before, after, at, act):
  match before:
    case Nil{}: {==}
    case +block <> +rest:
      %O.add_after(L.length(rest), at) : {
        L.act_at(header, L.whole(rest, block <> after), Nil{}, _, act) ==
          L.act_at(header, after, block <> rest, at, act) : List<&2, L.Block>}
      an_act_reaches_its_place(header, rest, block <> after, 1n+at, act)

law an_act_on_the_first_later_block:
  for +header: Nat
  for +before: List<&2, L.Block>
  for +after: List<&2, L.Block>
  for +act: L.Act
  {L.act_at(header, L.whole(before, after), Nil{}, L.length(before), act) == L.act_at(header, after, before, 0n, act) :
    List<&2, L.Block>}

def an_act_on_the_first_later_block(header, before, after, act):
  %O.nothing_more(L.length(before)) : {
    L.act_at(header, L.whole(before, after), Nil{}, _, act) == L.act_at(header, after, before, 0n, act) :
      List<&2, L.Block>}
  an_act_reaches_its_place(header, before, after, 0n, act)

def L.a_kept_block_used_again_is_the_block_it_was(header, before, bytes, after):
  +pool = L.whole(before, L.Used{bytes} <> after)
  +then = L.whole(before, L.Kept{bytes} <> after)
  +at = L.length(before)
  Equal.trans(List<&2, L.Block>, L.act_at(header, L.act_at(header, pool, Nil{}, at, L.Keep{}), Nil{}, at, L.Reuse{}),
    L.act_at(header, then, Nil{}, at, L.Reuse{}), pool,
    Equal.cong(List<&2, L.Block>, List<&2, L.Block>, x => L.act_at(header, x, Nil{}, at, L.Reuse{}),
      L.act_at(header, pool, Nil{}, at, L.Keep{}), then,
      an_act_on_the_first_later_block(header, before, L.Used{bytes} <> after, L.Keep{})),
    an_act_on_the_first_later_block(header, before, L.Kept{bytes} <> after, L.Reuse{}))
