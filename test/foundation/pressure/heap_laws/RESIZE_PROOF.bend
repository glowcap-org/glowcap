import Base
import ./LAWS.bend as L
import ./SERVE.bend as S
import ./HOLD.bend as H
import ./BLOCK_PROOF.bend as Block
import ./KEPT_PROOF.bend as Kept
import ./ORDER.bend as O

# The blocks a growing one takes are not in use, so every block in use is past
# them.
law taking_a_block_uses_nothing:
  for +enough: Bool
  for +growth: L.Growth
  for +bytes: Nat
  for +after: List<&2, L.Block>
  for +rest: List<&2, L.Block>
  for +same: {L.in_use(rest) == L.in_use(after) : List<&2, Nat>}
  for +later: {L.in_use(Block.left(growth, rest)) == L.in_use(rest) : List<&2, Nat>}
  {L.in_use(Block.left(L.grown_or(enough, bytes, after, L.one_more(growth)), after)) == L.in_use(after) : List<&2, Nat>}

def taking_a_block_uses_nothing(enough, growth, bytes, after, rest, same, later):
  match enough growth:
    case True{} _: {==}
    case False{} L.Stuck{}: {==}
    case False{} L.Grown{_, _, +left}:
      Equal.trans(List<&2, Nat>, L.in_use(left), L.in_use(rest), L.in_use(after), later, same)

law growing_uses_nothing:
  for +header: Nat
  for +size: Nat
  for +after: List<&2, L.Block>
  for +bytes: Nat
  {L.in_use(Block.left(L.grow(header, size, after, bytes), after)) == L.in_use(after) : List<&2, Nat>}

def growing_uses_nothing(header, size, after, bytes):
  match after:
    case Nil{}: taking_a_block_uses_nothing(Nat.is_le(size, bytes), L.Stuck{}, bytes, Nil{}, Nil{}, {==}, {==})
    case L.Used{+next} <> +rest:
      taking_a_block_uses_nothing(Nat.is_le(size, bytes), L.Stuck{}, bytes, L.Used{next} <> rest, L.Used{next} <> rest,
        {==}, {==})
    case L.Free{+next} <> +rest:
      +more = Nat.add(Nat.add(bytes, header), next)
      taking_a_block_uses_nothing(Nat.is_le(size, bytes), L.grow(header, size, rest, more), bytes, L.Free{next} <> rest,
        rest, {==}, growing_uses_nothing(header, size, rest, more))
    case L.Kept{+next} <> +rest:
      +more = Nat.add(Nat.add(bytes, header), next)
      taking_a_block_uses_nothing(Nat.is_le(size, bytes), L.grow(header, size, rest, more), bytes, L.Kept{next} <> rest,
        rest, {==}, growing_uses_nothing(header, size, rest, more))

# Growth is refused exactly when the room runs out.

law the_room_past_a_block:
  for +header: Nat
  for +bytes: Nat
  for +next: Nat
  for +rest: Nat
  {Nat.add(Nat.add(Nat.add(bytes, header), next), rest) == Nat.add(bytes, Nat.add(Nat.add(header, next), rest)) : Nat}

def the_room_past_a_block(header, bytes, next, rest):
  Equal.trans(Nat, Nat.add(Nat.add(Nat.add(bytes, header), next), rest),
    Nat.add(Nat.add(bytes, Nat.add(header, next)), rest), Nat.add(bytes, Nat.add(Nat.add(header, next), rest)),
    Equal.cong(Nat, Nat, x => Nat.add(x, rest), Nat.add(Nat.add(bytes, header), next), Nat.add(bytes, Nat.add(header, next)),
      O.sum_associates(bytes, header, next)), O.sum_associates(bytes, Nat.add(header, next), rest))

law with_nothing_after_the_size_must_fit:
  for +enough: Bool
  for +size: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  for +told: {Nat.is_le(size, bytes) == enough : Bool}
  {L.grows(L.grown_or(enough, bytes, after, L.Stuck{})) == Nat.is_le(size, Nat.add(bytes, 0n)) : Bool}

def with_nothing_after_the_size_must_fit(enough, size, bytes, after, told):
  match enough:
    case True{}:
      %Equal.sym(Nat, Nat.add(bytes, 0n), bytes, O.nothing_more(bytes)) : {True{} == Nat.is_le(size, _) : Bool}
      Equal.sym(Bool, Nat.is_le(size, bytes), True{}, told)
    case False{}:
      %Equal.sym(Nat, Nat.add(bytes, 0n), bytes, O.nothing_more(bytes)) : {False{} == Nat.is_le(size, _) : Bool}
      Equal.sym(Bool, Nat.is_le(size, bytes), False{}, told)

law one_more_grows_the_same:
  for +growth: L.Growth
  {L.grows(L.one_more(growth)) == L.grows(growth) : Bool}

def one_more_grows_the_same(growth):
  match growth:
    case L.Stuck{}: {==}
    case L.Grown{_, _, _}: {==}

law with_a_block_after_there_is_more_room:
  for +enough: Bool
  for +growth: L.Growth
  for +header: Nat
  for +size: Nat
  for +bytes: Nat
  for +next: Nat
  for +after: List<&2, L.Block>
  for +room: Nat
  for +told: {Nat.is_le(size, bytes) == enough : Bool}
  for +later: {L.grows(growth) == Nat.is_le(size, Nat.add(Nat.add(Nat.add(bytes, header), next), room)) : Bool}
  {L.grows(L.grown_or(enough, bytes, after, L.one_more(growth))) ==
    Nat.is_le(size, Nat.add(bytes, Nat.add(Nat.add(header, next), room))) : Bool}

def with_a_block_after_there_is_more_room(enough, growth, header, size, bytes, next, after, room, told, later):
  match enough:
    case True{}:
      +all = Nat.add(bytes, Nat.add(Nat.add(header, next), room))
      Equal.sym(Bool, Nat.is_le(size, all), True{},
        O.onward(size, bytes, all, told, O.more_is_more(bytes, Nat.add(Nat.add(header, next), room))))
    case False{}:
      %the_room_past_a_block(header, bytes, next, room) : {L.grows(L.one_more(growth)) == Nat.is_le(size, _) : Bool}
      Equal.trans(Bool, L.grows(L.one_more(growth)), L.grows(growth),
        Nat.is_le(size, Nat.add(Nat.add(Nat.add(bytes, header), next), room)), one_more_grows_the_same(growth), later)

law a_block_grows_when_there_is_room:
  for +header: Nat
  for +size: Nat
  for +after: List<&2, L.Block>
  for +bytes: Nat
  {L.grows(L.grow(header, size, after, bytes)) == Nat.is_le(size, Nat.add(bytes, L.unused(header, after))) : Bool}

def a_block_grows_when_there_is_room(header, size, after, bytes):
  match after:
    case Nil{}: with_nothing_after_the_size_must_fit(Nat.is_le(size, bytes), size, bytes, Nil{}, {==})
    case L.Used{+next} <> +rest:
      with_nothing_after_the_size_must_fit(Nat.is_le(size, bytes), size, bytes, L.Used{next} <> rest, {==})
    case L.Free{+next} <> +rest:
      +more = Nat.add(Nat.add(bytes, header), next)
      with_a_block_after_there_is_more_room(Nat.is_le(size, bytes), L.grow(header, size, rest, more), header, size, bytes,
        next, L.Free{next} <> rest, L.unused(header, rest), {==}, a_block_grows_when_there_is_room(header, size, rest, more))
    case L.Kept{+next} <> +rest:
      +more = Nat.add(Nat.add(bytes, header), next)
      with_a_block_after_there_is_more_room(Nat.is_le(size, bytes), L.grow(header, size, rest, more), header, size, bytes,
        next, L.Kept{next} <> rest, L.unused(header, rest), {==}, a_block_grows_when_there_is_room(header, size, rest, more))

# A block past the earlier ones is found at its place.

law past_one_block:
  for +header: Nat
  for +block: L.Block
  for +after: List<&2, L.Block>
  for +at: Nat
  for +size: Nat
  {L.resizes(header, block <> after, 1n+at, size) == L.resizes(header, after, at, size) : Bool}

def past_one_block(header, block, after, at, size):
  match block:
    case L.Free{_}: {==}
    case L.Used{_}: {==}
    case L.Kept{_}: {==}

law an_answer_reaches_its_place:
  for +header: Nat
  for +before: List<&2, L.Block>
  for +after: List<&2, L.Block>
  for +at: Nat
  for +size: Nat
  {L.resizes(header, L.whole(before, after), Nat.add(L.length(before), at), size) == L.resizes(header, after, at, size) :
    Bool}

def an_answer_reaches_its_place(header, before, after, at, size):
  match before:
    case Nil{}: {==}
    case +block <> +rest:
      %O.add_after(L.length(rest), at) : {
        L.resizes(header, L.whole(rest, block <> after), _, size) == L.resizes(header, after, at, size) : Bool}
      Equal.trans(Bool, L.resizes(header, L.whole(rest, block <> after), Nat.add(L.length(rest), 1n+at), size),
        L.resizes(header, block <> after, 1n+at, size), L.resizes(header, after, at, size),
        an_answer_reaches_its_place(header, rest, block <> after, 1n+at, size), past_one_block(header, block, after, at, size))

law an_answer_at_the_first_later_block:
  for +header: Nat
  for +before: List<&2, L.Block>
  for +bytes: Nat
  for +after: List<&2, L.Block>
  for +size: Nat
  {L.resizes(header, L.whole(before, L.Used{bytes} <> after), L.length(before), size) ==
    L.grows(L.grow(header, size, after, bytes)) : Bool}

def an_answer_at_the_first_later_block(header, before, bytes, after, size):
  %O.nothing_more(L.length(before)) : {
    L.resizes(header, L.whole(before, L.Used{bytes} <> after), _, size) == L.grows(L.grow(header, size, after, bytes)) :
      Bool}
  an_answer_reaches_its_place(header, before, L.Used{bytes} <> after, 0n, size)

def L.a_block_is_resized_in_place_when_there_is_room_and_only_then(header, before, bytes, after, size):
  Equal.trans(Bool, L.resizes(header, L.whole(before, L.Used{bytes} <> after), L.length(before), size),
    L.grows(L.grow(header, size, after, bytes)), Nat.is_le(size, Nat.add(bytes, L.unused(header, after))),
    an_answer_at_the_first_later_block(header, before, bytes, after, size),
    a_block_grows_when_there_is_room(header, size, after, bytes))

law a_join_leaves_the_room:
  for +header: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  {L.unused(header, L.join_next(header, bytes, after)) == Nat.add(Nat.add(header, bytes), L.unused(header, after)) : Nat}

def a_join_leaves_the_room(header, bytes, after):
  match after:
    case Nil{}: {==}
    case L.Used{_} <> _: {==}
    case L.Kept{_} <> _: {==}
    case L.Free{+next} <> +rest: Block.a_join_spans_both(header, bytes, next, L.unused(header, rest))

law joining_leaves_the_room:
  for +header: Nat
  for +pool: List<&2, L.Block>
  {L.unused(header, L.joined(header, pool)) == L.unused(header, pool) : Nat}

def joining_leaves_the_room(header, pool):
  match pool:
    case Nil{}: {==}
    case L.Used{_} <> _: {==}
    case L.Free{+bytes} <> +rest:
      %joining_leaves_the_room(header, rest) : {
        L.unused(header, L.join_next(header, bytes, L.joined(header, rest))) == Nat.add(Nat.add(header, bytes), _) : Nat}
      a_join_leaves_the_room(header, bytes, L.joined(header, rest))
    case L.Kept{+bytes} <> +rest:
      %joining_leaves_the_room(header, rest) : {
        L.unused(header, L.join_next(header, bytes, L.joined(header, rest))) == Nat.add(Nat.add(header, bytes), _) : Nat}
      a_join_leaves_the_room(header, bytes, L.joined(header, rest))

def L.a_kept_block_costs_no_resize(header, before, bytes, after, size):
  +then = L.joined(header, after)
  +one = L.resizes(header, L.whole(before, L.Used{bytes} <> after), L.length(before), size)
  +two = L.resizes(header, L.whole(before, L.Used{bytes} <> then), L.length(before), size)
  Equal.trans(Bool, one, Nat.is_le(size, Nat.add(bytes, L.unused(header, after))), two,
    L.a_block_is_resized_in_place_when_there_is_room_and_only_then(header, before, bytes, after, size),
    Equal.trans(Bool, Nat.is_le(size, Nat.add(bytes, L.unused(header, after))),
      Nat.is_le(size, Nat.add(bytes, L.unused(header, then))), two,
      Equal.cong(Nat, Bool, x => Nat.is_le(size, Nat.add(bytes, x)), L.unused(header, after), L.unused(header, then),
        Equal.sym(Nat, L.unused(header, then), L.unused(header, after), joining_leaves_the_room(header, after))),
      Equal.sym(Bool, two, Nat.is_le(size, Nat.add(bytes, L.unused(header, then))),
        L.a_block_is_resized_in_place_when_there_is_room_and_only_then(header, before, bytes, then, size))))

# What a refusal leaves.

def one_of(yes: Bool, one: List<&2, L.Block>, two: List<&2, L.Block>) -> List<&2, L.Block>:
  match yes:
    case True{}: one
    case False{}: two

law a_block_that_does_not_grow_stays:
  for +growth: L.Growth
  for +header: Nat
  for +before: List<&2, L.Block>
  for +size: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  for +no: {L.grows(growth) == False{} : Bool}
  {L.resize_to(growth, header, before, size, bytes, after) == L.whole(before, L.Used{bytes} <> after) : List<&2, L.Block>}

def a_block_that_does_not_grow_stays(growth, header, before, size, bytes, after, no):
  match growth:
    case L.Stuck{}: {==}
    case L.Grown{_, +all, +rest}:
      +one = L.cut(header, before, size, all, rest)
      +two = L.whole(before, L.Used{bytes} <> after)
      Equal.cong(Bool, List<&2, L.Block>, x => one_of(x, one, two), True{}, False{}, no)

law a_refusal_changes_no_block:
  for +header: Nat
  for +after: List<&2, L.Block>
  for +before: List<&2, L.Block>
  for +at: Nat
  for +size: Nat
  for +no: {L.resizes(header, after, at, size) == False{} : Bool}
  {L.act_at(header, after, before, at, L.Resize{size}) == L.whole(before, after) : List<&2, L.Block>}

def a_refusal_changes_no_block(header, after, before, at, size, no):
  match after at:
    case Nil{} _: {==}
    case L.Free{_} <> _ 0n: {==}
    case L.Kept{_} <> _ 0n: {==}
    case L.Used{+bytes} <> +rest 0n:
      a_block_that_does_not_grow_stays(L.grow(header, size, rest, bytes), header, before, size, bytes, rest, no)
    case +block <> +rest 1n+ +n:
      a_refusal_changes_no_block(header, rest, block <> before, n, size,
        Equal.trans(Bool, L.resizes(header, rest, n, size), L.resizes(header, block <> rest, 1n+n, size), False{},
          Equal.sym(Bool, L.resizes(header, block <> rest, 1n+n, size), L.resizes(header, rest, n, size),
            past_one_block(header, block, rest, n, size)), no))

def L.a_refused_resize_changes_no_block(header, pool, at, size, refused):
  a_refusal_changes_no_block(header, pool, Nil{}, at, size, refused)

law a_refusal_changes_no_pool:
  for +header: Nat
  for +pools: List<&2, S.Pool>
  for +at: Nat
  for +place: Nat
  for +size: Nat
  for +no: {S.resizes_in(header, pools, at, place, size) == False{} : Bool}
  {S.resize_in(header, pools, at, place, size) == pools : List<&2, S.Pool>}

def a_refusal_changes_no_pool(header, pools, at, place, size, no):
  match pools at:
    case Nil{} _: {==}
    case S.Pool{+live, +blocks} <> +rest 0n:
      Equal.cong(List<&2, L.Block>, List<&2, S.Pool>, x => S.Pool{live, x} <> rest,
        L.act_at(header, blocks, Nil{}, place, L.Resize{size}), blocks,
        a_refusal_changes_no_block(header, blocks, Nil{}, place, size, no))
    case +pool <> +rest 1n+ +n:
      Equal.cong(List<&2, S.Pool>, List<&2, S.Pool>, x => pool <> x, S.resize_in(header, rest, n, place, size), rest,
        a_refusal_changes_no_pool(header, rest, n, place, size, no))

law either_answer_leaves_the_heap:
  for +fits: Bool
  for +heap: S.Heap
  {S.after(S.served_if(fits, heap)) == heap : S.Heap}

def either_answer_leaves_the_heap(fits, heap):
  match fits:
    case True{}: {==}
    case False{}: {==}

law a_refused_answer_did_not_fit:
  for +fits: Bool
  for +heap: S.Heap
  for +no: {S.refused(S.served_if(fits, heap)) == True{} : Bool}
  {fits == False{} : Bool}

def a_refused_answer_did_not_fit(fits, heap, no):
  match fits:
    case True{}: Equal.sym(Bool, False{}, True{}, no)
    case False{}: {==}

def S.a_refused_resize_changes_nothing(shape, at, place, size, heap, no):
  match shape heap:
    case S.Shape{+header, _, _, H.Shape{_, _, _}} S.Heap{+pools, +large, +books, +left}:
      +fits = S.resizes_in(header, pools, at, place, size)
      +then : S.Heap = S.Heap{S.resize_in(header, pools, at, place, size), large, books, left}
      Equal.trans(S.Heap, S.after(S.served_if(fits, then)), then, S.Heap{pools, large, books, left},
        either_answer_leaves_the_heap(fits, then),
        Equal.cong(List<&2, S.Pool>, S.Heap, x => S.Heap{x, large, books, left},
          S.resize_in(header, pools, at, place, size), pools,
          a_refusal_changes_no_pool(header, pools, at, place, size, a_refused_answer_did_not_fit(fits, then, no))))

# What a resize that fits leaves.

# The block at a place, and the pool without it, past the earlier blocks.
law a_size_past_one_block:
  for +block: L.Block
  for +after: List<&2, L.Block>
  for +at: Nat
  {L.used_size(block <> after, 1n+at) == L.used_size(after, at) : Nat}

def a_size_past_one_block(block, after, at):
  match block:
    case L.Free{_}: {==}
    case L.Used{_}: {==}
    case L.Kept{_}: {==}

law a_size_reaches_its_place:
  for +before: List<&2, L.Block>
  for +after: List<&2, L.Block>
  for +at: Nat
  {L.used_size(L.whole(before, after), Nat.add(L.length(before), at)) == L.used_size(after, at) : Nat}

def a_size_reaches_its_place(before, after, at):
  match before:
    case Nil{}: {==}
    case +block <> +rest:
      %O.add_after(L.length(rest), at) : {L.used_size(L.whole(rest, block <> after), _) == L.used_size(after, at) : Nat}
      Equal.trans(Nat, L.used_size(L.whole(rest, block <> after), Nat.add(L.length(rest), 1n+at)),
        L.used_size(block <> after, 1n+at), L.used_size(after, at), a_size_reaches_its_place(rest, block <> after, 1n+at),
        a_size_past_one_block(block, after, at))

law the_size_of_the_first_later_block:
  for +before: List<&2, L.Block>
  for +bytes: Nat
  for +after: List<&2, L.Block>
  {L.used_size(L.whole(before, L.Used{bytes} <> after), L.length(before)) == bytes : Nat}

def the_size_of_the_first_later_block(before, bytes, after):
  %O.nothing_more(L.length(before)) : {L.used_size(L.whole(before, L.Used{bytes} <> after), _) == bytes : Nat}
  a_size_reaches_its_place(before, L.Used{bytes} <> after, 0n)

law the_others_past_the_earlier_blocks:
  for +before: List<&2, L.Block>
  for +after: List<&2, L.Block>
  for +at: Nat
  {L.without(L.whole(before, after), Nat.add(L.length(before), at)) == L.whole(before, L.without(after, at)) :
    List<&2, L.Block>}

def the_others_past_the_earlier_blocks(before, after, at):
  match before:
    case Nil{}: {==}
    case +block <> +rest:
      %O.add_after(L.length(rest), at) : {
        L.without(L.whole(rest, block <> after), _) == L.whole(rest, block <> L.without(after, at)) : List<&2, L.Block>}
      the_others_past_the_earlier_blocks(rest, block <> after, 1n+at)

law the_others_of_the_first_later_block:
  for +before: List<&2, L.Block>
  for +block: L.Block
  for +after: List<&2, L.Block>
  {L.without(L.whole(before, block <> after), L.length(before)) == L.whole(before, after) : List<&2, L.Block>}

def the_others_of_the_first_later_block(before, block, after):
  %O.nothing_more(L.length(before)) : {
    L.without(L.whole(before, block <> after), _) == L.whole(before, after) : List<&2, L.Block>}
  the_others_past_the_earlier_blocks(before, block <> after, 0n)

def reaches(+size: Nat, growth: L.Growth) -> Bool:
  match growth:
    case L.Stuck{}: True{}
    case L.Grown{_, all, _}: Nat.is_le(size, all)

law one_more_reaches_the_same:
  for +size: Nat
  for +growth: L.Growth
  for +later: {reaches(size, growth) == True{} : Bool}
  {reaches(size, L.one_more(growth)) == True{} : Bool}

def one_more_reaches_the_same(size, growth, later):
  match growth:
    case L.Stuck{}: {==}
    case L.Grown{_, _, _}: later

law enough_reaches:
  for +enough: Bool
  for +size: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  for +onward: L.Growth
  for +told: {Nat.is_le(size, bytes) == enough : Bool}
  for +later: {reaches(size, onward) == True{} : Bool}
  {reaches(size, L.grown_or(enough, bytes, after, onward)) == True{} : Bool}

def enough_reaches(enough, size, bytes, after, onward, told, later):
  match enough:
    case True{}: told
    case False{}: later

law a_block_that_grows_reaches_the_size:
  for +header: Nat
  for +size: Nat
  for +after: List<&2, L.Block>
  for +bytes: Nat
  {reaches(size, L.grow(header, size, after, bytes)) == True{} : Bool}

def a_block_that_grows_reaches_the_size(header, size, after, bytes):
  match after:
    case Nil{}: enough_reaches(Nat.is_le(size, bytes), size, bytes, Nil{}, L.Stuck{}, {==}, {==})
    case L.Used{+next} <> +rest:
      enough_reaches(Nat.is_le(size, bytes), size, bytes, L.Used{next} <> rest, L.Stuck{}, {==}, {==})
    case L.Free{+next} <> +rest:
      +more = L.grow(header, size, rest, Nat.add(Nat.add(bytes, header), next))
      enough_reaches(Nat.is_le(size, bytes), size, bytes, L.Free{next} <> rest, L.one_more(more), {==},
        one_more_reaches_the_same(size, more,
          a_block_that_grows_reaches_the_size(header, size, rest, Nat.add(Nat.add(bytes, header), next))))
    case L.Kept{+next} <> +rest:
      +more = L.grow(header, size, rest, Nat.add(Nat.add(bytes, header), next))
      enough_reaches(Nat.is_le(size, bytes), size, bytes, L.Kept{next} <> rest, L.one_more(more), {==},
        one_more_reaches_the_same(size, more,
          a_block_that_grows_reaches_the_size(header, size, rest, Nat.add(Nat.add(bytes, header), next))))

def is_short(spare: L.Room) -> Bool:
  match spare:
    case L.Short{}: True{}
    case L.Left{_}: False{}

law too_short_is_no_more:
  for +need: Nat
  for +bytes: Nat
  for +short: {is_short(L.room(need, bytes)) == True{} : Bool}
  {Nat.is_le(bytes, need) == True{} : Bool}

def too_short_is_no_more(need, bytes, short):
  match need bytes:
    case 0n +b: O.not_both(Nat.is_le(b, 0n), True{}, short)
    case 1n+_ 0n: {==}
    case 1n+ +n 1n+ +b: too_short_is_no_more(n, b, short)

law a_cut_block_is_within:
  for +spare: L.Room
  for +header: Nat
  for +before: List<&2, L.Block>
  for +size: Nat
  for +all: Nat
  for +rest: List<&2, L.Block>
  for +told: {L.room(Nat.add(size, header), all) == spare : L.Room}
  for +enough: {Nat.is_le(size, all) == True{} : Bool}
  {L.within(size, header, L.used_size(L.cut_to(spare, header, before, size, all, rest), L.length(before))) == True{} :
    Bool}

def a_cut_block_is_within(spare, header, before, size, all, rest, told, enough):
  match spare:
    case L.Short{}:
      %Equal.sym(Nat, L.used_size(L.whole(before, L.Used{all} <> rest), L.length(before)), all,
        the_size_of_the_first_later_block(before, all, rest)) : {L.within(size, header, _) == True{} : Bool}
      %Equal.sym(Bool, Nat.is_le(size, all), True{}, enough) : {
        Bool.and(_, Nat.is_le(all, Nat.add(size, header))) == True{} : Bool}
      too_short_is_no_more(Nat.add(size, header), all,
        Equal.cong(L.Room, Bool, x => is_short(x), L.room(Nat.add(size, header), all), L.Short{}, told))
    case L.Left{+more}:
      +next = L.join_next(header, more, rest)
      %Equal.sym(Nat, L.used_size(L.whole(before, L.Used{size} <> next), L.length(before)), size,
        the_size_of_the_first_later_block(before, size, next)) : {L.within(size, header, _) == True{} : Bool}
      %Equal.sym(Bool, Nat.is_le(size, size), True{}, O.same(size)) : {
        Bool.and(_, Nat.is_le(size, Nat.add(size, header))) == True{} : Bool}
      O.more_is_more(size, header)

law a_grown_block_is_within:
  for +growth: L.Growth
  for +header: Nat
  for +before: List<&2, L.Block>
  for +size: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  for +fits: {L.grows(growth) == True{} : Bool}
  for +enough: {reaches(size, growth) == True{} : Bool}
  {L.within(size, header, L.used_size(L.resize_to(growth, header, before, size, bytes, after), L.length(before))) ==
    True{} : Bool}

def a_grown_block_is_within(growth, header, before, size, bytes, after, fits, enough):
  match growth:
    case L.Stuck{}:
      O.not_both(L.within(size, header, L.used_size(L.whole(before, L.Used{bytes} <> after), L.length(before))), True{}, fits)
    case L.Grown{_, +all, +rest}:
      a_cut_block_is_within(L.room(Nat.add(size, header), all), header, before, size, all, rest, {==}, enough)

def L.a_resized_block_has_the_size_asked_for(header, before, bytes, after, size, fits):
  +pool = L.whole(before, L.Used{bytes} <> after)
  +at = L.length(before)
  +growth = L.grow(header, size, after, bytes)
  +then = L.resize_to(growth, header, before, size, bytes, after)
  %Equal.sym(List<&2, L.Block>, L.act_at(header, pool, Nil{}, at, L.Resize{size}), then,
    Kept.an_act_on_the_first_later_block(header, before, L.Used{bytes} <> after, L.Resize{size})) : {
    L.within(size, header, L.used_size(_, at)) == True{} : Bool}
  a_grown_block_is_within(growth, header, before, size, bytes, after,
    Equal.trans(Bool, L.grows(growth), L.resizes(header, pool, at, size), True{},
      Equal.sym(Bool, L.resizes(header, pool, at, size), L.grows(growth),
        an_answer_at_the_first_later_block(header, before, bytes, after, size)), fits),
    a_block_that_grows_reaches_the_size(header, size, after, bytes))

law a_cut_leaves_the_others_in_use:
  for +spare: L.Room
  for +header: Nat
  for +before: List<&2, L.Block>
  for +size: Nat
  for +all: Nat
  for +rest: List<&2, L.Block>
  {L.in_use(L.without(L.cut_to(spare, header, before, size, all, rest), L.length(before))) ==
    L.in_use(L.whole(before, rest)) : List<&2, Nat>}

def a_cut_leaves_the_others_in_use(spare, header, before, size, all, rest):
  match spare:
    case L.Short{}:
      Equal.cong(List<&2, L.Block>, List<&2, Nat>, x => L.in_use(x),
        L.without(L.whole(before, L.Used{all} <> rest), L.length(before)), L.whole(before, rest),
        the_others_of_the_first_later_block(before, L.Used{all}, rest))
    case L.Left{+more}:
      +next = L.join_next(header, more, rest)
      Equal.trans(List<&2, Nat>, L.in_use(L.without(L.whole(before, L.Used{size} <> next), L.length(before))),
        L.in_use(L.whole(before, next)), L.in_use(L.whole(before, rest)),
        Equal.cong(List<&2, L.Block>, List<&2, Nat>, x => L.in_use(x),
          L.without(L.whole(before, L.Used{size} <> next), L.length(before)), L.whole(before, next),
          the_others_of_the_first_later_block(before, L.Used{size}, next)),
        Block.same_use(before, next, rest, Block.joining_next_uses_nothing(header, more, rest)))

law a_resize_leaves_the_others_in_use:
  for +growth: L.Growth
  for +header: Nat
  for +before: List<&2, L.Block>
  for +size: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  for +same: {L.in_use(Block.left(growth, after)) == L.in_use(after) : List<&2, Nat>}
  {L.in_use(L.without(L.resize_to(growth, header, before, size, bytes, after), L.length(before))) ==
    L.in_use(L.whole(before, after)) : List<&2, Nat>}

def a_resize_leaves_the_others_in_use(growth, header, before, size, bytes, after, same):
  match growth:
    case L.Stuck{}:
      Equal.cong(List<&2, L.Block>, List<&2, Nat>, x => L.in_use(x),
        L.without(L.whole(before, L.Used{bytes} <> after), L.length(before)), L.whole(before, after),
        the_others_of_the_first_later_block(before, L.Used{bytes}, after))
    case L.Grown{_, +all, +rest}:
      Equal.trans(List<&2, Nat>, L.in_use(L.without(L.cut(header, before, size, all, rest), L.length(before))),
        L.in_use(L.whole(before, rest)), L.in_use(L.whole(before, after)),
        a_cut_leaves_the_others_in_use(L.room(Nat.add(size, header), all), header, before, size, all, rest),
        Block.same_use(before, rest, after, same))

def L.a_resize_changes_no_other_block_in_use(header, before, bytes, after, size):
  +pool = L.whole(before, L.Used{bytes} <> after)
  +at = L.length(before)
  +growth = L.grow(header, size, after, bytes)
  %Equal.sym(List<&2, L.Block>, L.act_at(header, pool, Nil{}, at, L.Resize{size}),
    L.resize_to(growth, header, before, size, bytes, after),
    Kept.an_act_on_the_first_later_block(header, before, L.Used{bytes} <> after, L.Resize{size})) : {
    L.in_use(L.without(_, at)) == L.in_use(L.whole(before, after)) : List<&2, Nat>}
  a_resize_leaves_the_others_in_use(growth, header, before, size, bytes, after, growing_uses_nothing(header, size, after, bytes))

def L.a_block_grows_over_kept_and_free_blocks(): {==}
