import Base
import ./LAWS.bend as L
import ./HOLD.bend as H
import ./SERVE.bend as S
import ./KEPT_PROOF.bend as Kept
import ./PEAK_PROOF.bend as K
import ./ORDER.bend as O

# One answer that brings another with it.
def brings(a: Bool, b: Bool) -> Bool:
  Bool.or(Bool.not(a), b)

law a_choice_is_there:
  for +a: Bool
  for +b: Bool
  {brings(a, Bool.or(a, b)) == True{} : Bool}

def a_choice_is_there(a, b):
  match a:
    case True{}: {==}
    case False{}: {==}

law a_second_choice_is_there:
  for +a: Bool
  for +b: Bool
  {brings(b, Bool.or(a, b)) == True{} : Bool}

def a_second_choice_is_there(a, b):
  match a b:
    case True{} True{}: {==}
    case True{} False{}: {==}
    case False{} True{}: {==}
    case False{} False{}: {==}

law one_brings_on:
  for +a: Bool
  for +b: Bool
  for +c: Bool
  for +one: {brings(a, b) == True{} : Bool}
  for +two: {brings(b, c) == True{} : Bool}
  {brings(a, c) == True{} : Bool}

def one_brings_on(a, b, c, one, two):
  match a b:
    case False{} _: {==}
    case True{} True{}: two
    case True{} False{}: O.not_both(c, True{}, one)

law either_brings:
  for +a: Bool
  for +b: Bool
  for +c: Bool
  for +one: {brings(a, c) == True{} : Bool}
  for +two: {brings(b, c) == True{} : Bool}
  {brings(Bool.or(a, b), c) == True{} : Bool}

def either_brings(a, b, c, one, two):
  match a:
    case True{}: one
    case False{}: two

law each_brings_its_own:
  for +a: Bool
  for +b: Bool
  for +c: Bool
  for +d: Bool
  for +one: {brings(a, c) == True{} : Bool}
  for +two: {brings(b, d) == True{} : Bool}
  {brings(Bool.or(a, b), Bool.or(c, d)) == True{} : Bool}

def each_brings_its_own(a, b, c, d, one, two):
  either_brings(a, b, Bool.or(c, d), one_brings_on(a, c, Bool.or(c, d), one, a_choice_is_there(c, d)),
    one_brings_on(b, d, Bool.or(c, d), two, a_second_choice_is_there(c, d)))

law it_brings_itself:
  for +a: Bool
  {brings(a, a) == True{} : Bool}

def it_brings_itself(a):
  match a:
    case True{}: {==}
    case False{}: {==}

law what_is_there:
  for +a: Bool
  for +b: Bool
  for +yes: {a == True{} : Bool}
  for +one: {brings(a, b) == True{} : Bool}
  {b == True{} : Bool}

def what_is_there(a, b, yes, one):
  match a:
    case True{}: one
    case False{}: O.not_both(b, True{}, yes)

law told_so:
  for +a: Bool
  for +b: Bool
  for +told: {a == b : Bool}
  for +later: {brings(b, b) == True{} : Bool}
  {brings(a, b) == True{} : Bool}

def told_so(a, b, told, later):
  %Equal.sym(Bool, a, b, told) : {brings(_, b) == True{} : Bool}
  later

law larger_serves_too_when:
  for +fits: Bool
  for +reach: Nat
  for +one: Nat
  for +two: Nat
  for +told: {Nat.is_le(reach, one) == fits : Bool}
  for +more: {Nat.is_le(one, two) == True{} : Bool}
  {brings(fits, Nat.is_le(reach, two)) == True{} : Bool}

def larger_serves_too_when(fits, reach, one, two, told, more):
  match fits:
    case False{}: {==}
    case True{}: O.onward(reach, one, two, told, more)

law larger_serves_too:
  for +reach: Nat
  for +one: Nat
  for +two: Nat
  for +more: {Nat.is_le(one, two) == True{} : Bool}
  {brings(Nat.is_le(reach, one), Nat.is_le(reach, two)) == True{} : Bool}

def larger_serves_too(reach, one, two, more):
  larger_serves_too_when(Nat.is_le(reach, one), reach, one, two, {==}, more)

# A join leaves a free block for every request that had one.

law a_joined_block_serves:
  for +header: Nat
  for +reach: Nat
  for +size: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  {brings(Nat.is_le(reach, bytes), S.has(S.AtLeast{reach, size}, L.join_next(header, bytes, after))) == True{} : Bool}

def a_joined_block_serves(header, reach, size, bytes, after):
  match after:
    case Nil{}: a_choice_is_there(Nat.is_le(reach, bytes), False{})
    case L.Used{+next} <> +rest:
      a_choice_is_there(Nat.is_le(reach, bytes), S.has(S.AtLeast{reach, size}, L.Used{next} <> rest))
    case L.Kept{+next} <> +rest:
      a_choice_is_there(Nat.is_le(reach, bytes), S.has(S.AtLeast{reach, size}, L.Kept{next} <> rest))
    case L.Free{+next} <> +rest:
      +all = Nat.add(Nat.add(bytes, header), next)
      +there = S.has(S.AtLeast{reach, size}, rest)
      one_brings_on(Nat.is_le(reach, bytes), Nat.is_le(reach, all), Bool.or(Nat.is_le(reach, all), there),
        larger_serves_too(reach, bytes, all,
          O.onward(bytes, Nat.add(bytes, header), all, O.more_is_more(bytes, header),
            O.more_is_more(Nat.add(bytes, header), next))), a_choice_is_there(Nat.is_le(reach, all), there))

law a_later_block_still_serves:
  for +header: Nat
  for +reach: Nat
  for +size: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  {brings(S.has(S.AtLeast{reach, size}, after), S.has(S.AtLeast{reach, size}, L.join_next(header, bytes, after))) ==
    True{} : Bool}

def a_later_block_still_serves(header, reach, size, bytes, after):
  match after:
    case Nil{}: {==}
    case L.Used{_} <> +rest: a_second_choice_is_there(Nat.is_le(reach, bytes), S.has(S.AtLeast{reach, size}, rest))
    case L.Kept{_} <> +rest: a_second_choice_is_there(Nat.is_le(reach, bytes), S.has(S.AtLeast{reach, size}, rest))
    case L.Free{+next} <> +rest:
      +all = Nat.add(Nat.add(bytes, header), next)
      +there = S.has(S.AtLeast{reach, size}, rest)
      each_brings_its_own(Nat.is_le(reach, next), there, Nat.is_le(reach, all), there,
        larger_serves_too(reach, next, all, O.more_before(Nat.add(bytes, header), next)), it_brings_itself(there))

law a_joined_pool_still_serves:
  for +header: Nat
  for +reach: Nat
  for +size: Nat
  for +blocks: List<&2, L.Block>
  {brings(S.has(S.AtLeast{reach, size}, blocks), S.has(S.AtLeast{reach, size}, L.joined(header, blocks))) == True{} : Bool}

def a_joined_pool_still_serves(header, reach, size, blocks):
  match blocks:
    case Nil{}: {==}
    case L.Used{_} <> +rest: a_joined_pool_still_serves(header, reach, size, rest)
    case L.Kept{+bytes} <> +rest:
      +after = L.joined(header, rest)
      one_brings_on(S.has(S.AtLeast{reach, size}, rest), S.has(S.AtLeast{reach, size}, after),
        S.has(S.AtLeast{reach, size}, L.join_next(header, bytes, after)),
        a_joined_pool_still_serves(header, reach, size, rest),
        a_later_block_still_serves(header, reach, size, bytes, after))
    case L.Free{+bytes} <> +rest:
      +after = L.joined(header, rest)
      +there = S.has(S.AtLeast{reach, size}, L.join_next(header, bytes, after))
      either_brings(Nat.is_le(reach, bytes), S.has(S.AtLeast{reach, size}, rest), there,
        a_joined_block_serves(header, reach, size, bytes, after),
        one_brings_on(S.has(S.AtLeast{reach, size}, rest), S.has(S.AtLeast{reach, size}, after), there,
          a_joined_pool_still_serves(header, reach, size, rest),
          a_later_block_still_serves(header, reach, size, bytes, after)))

law joined_pools_still_serve:
  for +header: Nat
  for +reach: Nat
  for +size: Nat
  for +pools: List<&2, S.Pool>
  {brings(S.has_in(S.AtLeast{reach, size}, pools), S.has_in(S.AtLeast{reach, size}, S.join_all(header, pools))) ==
    True{} : Bool}

def joined_pools_still_serve(header, reach, size, pools):
  match pools:
    case Nil{}: {==}
    case S.Pool{_, +blocks} <> +rest:
      each_brings_its_own(S.has(S.AtLeast{reach, size}, blocks), S.has_in(S.AtLeast{reach, size}, rest),
        S.has(S.AtLeast{reach, size}, L.joined(header, blocks)),
        S.has_in(S.AtLeast{reach, size}, S.join_all(header, rest)),
        a_joined_pool_still_serves(header, reach, size, blocks), joined_pools_still_serve(header, reach, size, rest))

# Blocks joined first do not change what joining all of them leaves.

law a_block_joined_first:
  for +header: Nat
  for +after: List<&2, L.Block>
  for +before: List<&2, L.Block>
  for +place: Nat
  {L.joined(header, L.act_at(header, after, before, place, L.Join{})) == L.joined(header, L.whole(before, after)) :
    List<&2, L.Block>}

def a_block_joined_first(header, after, before, place):
  match after place:
    case Nil{} _: {==}
    case L.Free{_} <> _ 0n: {==}
    case L.Used{_} <> _ 0n: {==}
    case L.Kept{+bytes} <> +rest 0n: L.joining_one_block_first_ends_the_same(header, before, bytes, rest)
    case +block <> +rest 1n+ +n: a_block_joined_first(header, rest, block <> before, n)

law a_pick_joined_first:
  for +header: Nat
  for +pools: List<&2, S.Pool>
  for +at: Nat
  for +place: Nat
  {S.join_all(header, S.join_one(header, pools, at, place)) == S.join_all(header, pools) : List<&2, S.Pool>}

def a_pick_joined_first(header, pools, at, place):
  match pools at:
    case Nil{} _: {==}
    case S.Pool{+live, +blocks} <> +rest 0n:
      Equal.cong(List<&2, L.Block>, List<&2, S.Pool>, x => S.Pool{live, x} <> S.join_all(header, rest),
        L.joined(header, L.act_at(header, blocks, Nil{}, place, L.Join{})), L.joined(header, blocks),
        a_block_joined_first(header, blocks, Nil{}, place))
    case S.Pool{+live, +blocks} <> +rest 1n+ +n:
      Equal.cong(List<&2, S.Pool>, List<&2, S.Pool>, x => S.Pool{live, L.joined(header, blocks)} <> x,
        S.join_all(header, S.join_one(header, rest, n, place)), S.join_all(header, rest),
        a_pick_joined_first(header, rest, n, place))

law picks_joined_first:
  for +header: Nat
  for +picks: List<&2, S.Pick>
  for +pools: List<&2, S.Pool>
  {S.join_all(header, S.join_picks(header, picks, pools)) == S.join_all(header, pools) : List<&2, S.Pool>}

def picks_joined_first(header, picks, pools):
  match picks:
    case Nil{}: {==}
    case S.Pick{+at, +place} <> +rest:
      +next = S.join_one(header, pools, at, place)
      Equal.trans(List<&2, S.Pool>, S.join_all(header, S.join_picks(header, rest, next)), S.join_all(header, next),
        S.join_all(header, pools), picks_joined_first(header, rest, next), a_pick_joined_first(header, pools, at, place))

law joining_twice_is_joining_once:
  for +header: Nat
  for +pools: List<&2, S.Pool>
  {S.join_all(header, S.join_all(header, pools)) == S.join_all(header, pools) : List<&2, S.Pool>}

def joining_twice_is_joining_once(header, pools):
  match pools:
    case Nil{}: {==}
    case S.Pool{+live, +blocks} <> +rest:
      +once = L.joined(header, blocks)
      Equal.trans(List<&2, S.Pool>, S.Pool{live, L.joined(header, once)} <> S.join_all(header, S.join_all(header, rest)),
        S.Pool{live, once} <> S.join_all(header, S.join_all(header, rest)), S.Pool{live, once} <> S.join_all(header, rest),
        Equal.cong(List<&2, L.Block>, List<&2, S.Pool>, x => S.Pool{live, x} <> S.join_all(header, S.join_all(header, rest)),
          L.joined(header, once), once,
          L.joining_with_nothing_kept_changes_nothing(header, once, L.joining_leaves_nothing_kept(header, blocks),
            L.joining_leaves_no_free_neighbors(header, blocks))),
        Equal.cong(List<&2, S.Pool>, List<&2, S.Pool>, x => S.Pool{live, once} <> x,
          S.join_all(header, S.join_all(header, rest)), S.join_all(header, rest), joining_twice_is_joining_once(header, rest)))

law a_join_keeps_no_size:
  for +header: Nat
  for +size: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  {S.has(S.Exact{size}, L.join_next(header, bytes, after)) == S.has(S.Exact{size}, after) : Bool}

def a_join_keeps_no_size(header, size, bytes, after):
  match after:
    case Nil{}: {==}
    case L.Free{_} <> _: {==}
    case L.Used{_} <> _: {==}
    case L.Kept{_} <> _: {==}

law a_joined_pool_has_no_kept_block:
  for +header: Nat
  for +size: Nat
  for +blocks: List<&2, L.Block>
  {S.has(S.Exact{size}, L.joined(header, blocks)) == False{} : Bool}

def a_joined_pool_has_no_kept_block(header, size, blocks):
  match blocks:
    case Nil{}: {==}
    case L.Used{_} <> +rest: a_joined_pool_has_no_kept_block(header, size, rest)
    case L.Free{+bytes} <> +rest:
      Equal.trans(Bool, S.has(S.Exact{size}, L.join_next(header, bytes, L.joined(header, rest))),
        S.has(S.Exact{size}, L.joined(header, rest)), False{},
        a_join_keeps_no_size(header, size, bytes, L.joined(header, rest)),
        a_joined_pool_has_no_kept_block(header, size, rest))
    case L.Kept{+bytes} <> +rest:
      Equal.trans(Bool, S.has(S.Exact{size}, L.join_next(header, bytes, L.joined(header, rest))),
        S.has(S.Exact{size}, L.joined(header, rest)), False{},
        a_join_keeps_no_size(header, size, bytes, L.joined(header, rest)),
        a_joined_pool_has_no_kept_block(header, size, rest))

law joined_pools_have_no_kept_block:
  for +header: Nat
  for +size: Nat
  for +pools: List<&2, S.Pool>
  {S.has_in(S.Exact{size}, S.join_all(header, pools)) == False{} : Bool}

def joined_pools_have_no_kept_block(header, size, pools):
  match pools:
    case Nil{}: {==}
    case S.Pool{_, +blocks} <> +rest:
      %Equal.sym(Bool, S.has(S.Exact{size}, L.joined(header, blocks)), False{},
        a_joined_pool_has_no_kept_block(header, size, blocks)) : {
        Bool.or(_, S.has_in(S.Exact{size}, S.join_all(header, rest))) == False{} : Bool}
      joined_pools_have_no_kept_block(header, size, rest)

# The search finds a block exactly when there is one.

def found(tried: S.Tried) -> Bool:
  match tried:
    case S.Missing{}: False{}
    case S.Found{_}: True{}

def placed_at(placed: S.Placed) -> Bool:
  match placed:
    case S.Nowhere{}: False{}
    case S.Into{_, _}: True{}

law one_more_block_tried:
  for +yes: Bool
  for +here: List<&2, L.Block>
  for +onward: S.Tried
  for +later: Bool
  for +same: {found(onward) == later : Bool}
  {found(S.found_or(yes, here, onward)) == Bool.or(yes, later) : Bool}

def one_more_block_tried(yes, here, onward, later, same):
  match yes:
    case True{}: {==}
    case False{}: same

law a_try_finds_what_is_there:
  for +header: Nat
  for +want: S.Want
  for +after: List<&2, L.Block>
  for +before: List<&2, L.Block>
  {found(S.try_blocks(header, want, after, before)) == S.has(want, after) : Bool}

def a_try_finds_what_is_there(header, want, after, before):
  match after:
    case Nil{}: {==}
    case +block <> +rest:
      one_more_block_tried(S.serves(want, block), S.use_block(header, want, before, block, rest),
        S.try_blocks(header, want, rest, block <> before), S.has(want, rest),
        a_try_finds_what_is_there(header, want, rest, block <> before))

law one_more_pool_tried:
  for +here: S.Tried
  for +onward: S.Placed
  for +live: Nat
  for +blocks: List<&2, L.Block>
  for +rest: List<&2, S.Pool>
  {placed_at(S.placed_or(here, live, blocks, rest, onward)) == Bool.or(found(here), placed_at(onward)) : Bool}

def one_more_pool_tried(here, onward, live, blocks, rest):
  match here onward:
    case S.Found{_} _: {==}
    case S.Missing{} S.Nowhere{}: {==}
    case S.Missing{} S.Into{_, _}: {==}

law a_heap_finds_what_is_there:
  for +header: Nat
  for +want: S.Want
  for +pools: List<&2, S.Pool>
  {placed_at(S.try_pools(header, want, pools)) == S.has_in(want, pools) : Bool}

def a_heap_finds_what_is_there(header, want, pools):
  match pools:
    case Nil{}: {==}
    case S.Pool{+live, +blocks} <> +rest:
      +here = S.try_blocks(header, want, blocks, Nil{})
      +onward = S.try_pools(header, want, rest)
      Equal.trans(Bool, placed_at(S.placed_or(here, live, blocks, rest, onward)), Bool.or(found(here), placed_at(onward)),
        Bool.or(S.has(want, blocks), S.has_in(want, rest)), one_more_pool_tried(here, onward, live, blocks, rest),
        Equal.trans(Bool, Bool.or(found(here), placed_at(onward)), Bool.or(S.has(want, blocks), placed_at(onward)),
          Bool.or(S.has(want, blocks), S.has_in(want, rest)),
          Equal.cong(Bool, Bool, x => Bool.or(x, placed_at(onward)), found(here), S.has(want, blocks),
            a_try_finds_what_is_there(header, want, blocks, Nil{})),
          Equal.cong(Bool, Bool, x => Bool.or(S.has(want, blocks), x), placed_at(onward), S.has_in(want, rest),
            a_heap_finds_what_is_there(header, want, rest))))

law a_kept_block_is_looked_for:
  for +asked: Bool
  for +placed: S.Placed
  for +there: Bool
  for +same: {placed_at(placed) == there : Bool}
  {placed_at(S.try_if(asked, placed)) == Bool.and(asked, there) : Bool}

def a_kept_block_is_looked_for(asked, placed, there, same):
  match asked:
    case True{}: same
    case False{}: {==}

# A request is refused when each try in turn fails.

def misses(here: Bool, later: Bool) -> Bool:
  Bool.and(Bool.not(here), later)

law a_failed_try_goes_on:
  for +placed: S.Placed
  for +pool: Nat
  for +large: List<&2, Nat>
  for +books: H.Books
  for +left: Nat
  for +joined: Nat
  for +onward: S.Answer
  for +there: Bool
  for +later: Bool
  for +one: {placed_at(placed) == there : Bool}
  for +two: {S.refused(onward) == later : Bool}
  {S.refused(S.or_else(placed, pool, large, books, left, joined, onward)) == misses(there, later) : Bool}

def a_failed_try_goes_on(placed, pool, large, books, left, joined, onward, there, later, one, two):
  match placed:
    case S.Into{_, _}:
      %one : {False{} == misses(_, later) : Bool}
      {==}
    case S.Nowhere{}:
      %one : {S.refused(onward) == misses(_, later) : Bool}
      two

law a_heap_that_cannot_grow_goes_on:
  for +count: Nat
  for +fits: Bool
  for +pool: Nat
  for +new: List<&2, L.Block>
  for +pools: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +books: H.Books
  for +left: Nat
  for +joined: Nat
  for +onward: S.Answer
  for +later: Bool
  for +two: {S.refused(onward) == later : Bool}
  {S.refused(S.grow_or(count, fits, pool, new, pools, large, books, left, joined, onward)) ==
    misses(Bool.or(Bool.not(S.is_none(count)), fits), later) : Bool}

def a_heap_that_cannot_grow_goes_on(count, fits, pool, new, pools, large, books, left, joined, onward, later, two):
  match count fits:
    case 1n+_ _: {==}
    case 0n True{}: {==}
    case 0n False{}: two

def all_miss(kept: Bool, free: Bool, some: Bool, more: Bool, joined: Bool) -> Bool:
  misses(kept, misses(free, misses(some, misses(more, misses(joined, True{})))))

law each_try_in_turn:
  for +header: Nat
  for +room: Nat
  for +most: Nat
  for +pool: Nat
  for +size: Nat
  for +reach: Nat
  for +exact: Bool
  for +picks: List<&2, S.Pick>
  for +pools: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +books: H.Books
  for +left: Nat
  {S.refused(S.alloc_small(header, room, most, pool, size, reach, exact, picks, S.Heap{pools, large, books, left})) ==
    all_miss(Bool.and(exact, S.has_in(S.Exact{size}, pools)), S.has_in(S.AtLeast{reach, size}, pools),
      S.has_in(S.AtLeast{reach, size}, S.join_picks(header, S.first_of(most, picks), pools)),
      Bool.or(Bool.not(S.is_none(H.empties(books))), S.has_room(pool, books)),
      S.has_in(S.AtLeast{reach, size}, S.join_all(header, S.join_picks(header, S.first_of(most, picks), pools)))) : Bool}

def each_try_in_turn(header, room, most, pool, size, reach, exact, picks, pools, large, books, left):
  +want : S.Want = S.AtLeast{reach, size}
  +first = S.first_of(most, picks)
  +count = S.how_many(first)
  +some = S.join_picks(header, first, pools)
  +new = L.cut(header, Nil{}, size, room, Nil{})
  +kept = Bool.and(exact, S.has_in(S.Exact{size}, pools))
  +free = S.has_in(want, pools)
  +more = Bool.or(Bool.not(S.is_none(H.empties(books))), S.has_room(pool, books))
  +all = misses(S.has_in(want, S.join_all(header, some)), True{})
  +last = S.last_try(header, pool, want, some, large, books, left)
  +grown = S.grow_or(H.empties(books), S.has_room(pool, books), pool, new, some, large, books, left, count, last)
  +third = S.join_first(header, pool, want, new, some, count, large, books, left)
  a_failed_try_goes_on(S.try_if(exact, S.try_pools(header, S.Exact{size}, pools)), pool, large, books, left, 0n,
    S.or_else(S.try_pools(header, want, pools), pool, large, books, left, 0n, third), kept,
    misses(free, misses(S.has_in(want, some), misses(more, all))),
    a_kept_block_is_looked_for(exact, S.try_pools(header, S.Exact{size}, pools), S.has_in(S.Exact{size}, pools),
      a_heap_finds_what_is_there(header, S.Exact{size}, pools)),
    a_failed_try_goes_on(S.try_pools(header, want, pools), pool, large, books, left, 0n, third, free,
      misses(S.has_in(want, some), misses(more, all)), a_heap_finds_what_is_there(header, want, pools),
      a_failed_try_goes_on(S.try_pools(header, want, some), pool, large, books, left, count, grown,
        S.has_in(want, some), misses(more, all), a_heap_finds_what_is_there(header, want, some),
        a_heap_that_cannot_grow_goes_on(H.empties(books), S.has_room(pool, books), pool, new, some, large, books, left,
          count, last, all,
          a_failed_try_goes_on(S.try_pools(header, want, S.join_all(header, some)), pool, large, books, left,
            S.kept_in(some), S.Refused{S.Heap{S.join_all(header, some), large, books, left}},
            S.has_in(want, S.join_all(header, some)), True{},
            a_heap_finds_what_is_there(header, want, S.join_all(header, some)), {==})))))

law no_more_to_miss:
  for +more: Bool
  {False{} == misses(more, False{}) : Bool}

def no_more_to_miss(more):
  match more:
    case True{}: {==}
    case False{}: {==}

law an_early_try_adds_nothing:
  for +early: Bool
  for +more: Bool
  for +joined: Bool
  for +brought: {brings(early, joined) == True{} : Bool}
  {misses(early, misses(more, misses(joined, True{}))) == misses(more, misses(joined, True{})) : Bool}

def an_early_try_adds_nothing(early, more, joined, brought):
  match early:
    case False{}: {==}
    case True{}:
      %Equal.sym(Bool, joined, True{}, brought) : {False{} == misses(more, misses(_, True{})) : Bool}
      no_more_to_miss(more)

law none_of_three:
  for +kept: Bool
  for +more: Bool
  for +joined: Bool
  {misses(kept, misses(more, misses(joined, True{}))) == Bool.not(Bool.or(kept, Bool.or(more, joined))) : Bool}

def none_of_three(kept, more, joined):
  match kept more joined:
    case True{} _ _: {==}
    case False{} True{} _: {==}
    case False{} False{} True{}: {==}
    case False{} False{} False{}: {==}

law only_the_last_try_counts:
  for +kept: Bool
  for +free: Bool
  for +some: Bool
  for +more: Bool
  for +joined: Bool
  for +one: {brings(free, joined) == True{} : Bool}
  for +two: {brings(some, joined) == True{} : Bool}
  {all_miss(kept, free, some, more, joined) == Bool.not(Bool.or(kept, Bool.or(more, joined))) : Bool}

def only_the_last_try_counts(kept, free, some, more, joined, one, two):
  +end = misses(more, misses(joined, True{}))
  Equal.trans(Bool, all_miss(kept, free, some, more, joined), misses(kept, end),
    Bool.not(Bool.or(kept, Bool.or(more, joined))),
    Equal.cong(Bool, Bool, x => misses(kept, x), misses(free, misses(some, end)), end,
      Equal.trans(Bool, misses(free, misses(some, end)), misses(free, end), end,
        Equal.cong(Bool, Bool, x => misses(free, x), misses(some, end), end,
          an_early_try_adds_nothing(some, more, joined, two)), an_early_try_adds_nothing(free, more, joined, one))),
    none_of_three(kept, more, joined))

law some_still_serve:
  for +header: Nat
  for +reach: Nat
  for +size: Nat
  for +some: List<&2, S.Pool>
  for +pools: List<&2, S.Pool>
  for +same: {S.has_in(S.AtLeast{reach, size}, S.join_all(header, some)) ==
    S.has_in(S.AtLeast{reach, size}, S.join_all(header, pools)) : Bool}
  {brings(S.has_in(S.AtLeast{reach, size}, some), S.has_in(S.AtLeast{reach, size}, S.join_all(header, pools))) ==
    True{} : Bool}

def some_still_serve(header, reach, size, some, pools, same):
  %same : {brings(S.has_in(S.AtLeast{reach, size}, some), _) == True{} : Bool}
  joined_pools_still_serve(header, reach, size, some)

law refused_without_a_place:
  for +header: Nat
  for +room: Nat
  for +most: Nat
  for +pool: Nat
  for +size: Nat
  for +reach: Nat
  for +exact: Bool
  for +picks: List<&2, S.Pick>
  for +pools: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +books: H.Books
  for +left: Nat
  {S.refused(S.alloc_small(header, room, most, pool, size, reach, exact, picks, S.Heap{pools, large, books, left})) ==
    Bool.not(Bool.or(Bool.and(exact, S.has_in(S.Exact{size}, pools)),
      Bool.or(Bool.or(Bool.not(S.is_none(H.empties(books))), S.has_room(pool, books)),
        S.has_in(S.AtLeast{reach, size}, S.join_all(header, pools))))) : Bool}

def refused_without_a_place(header, room, most, pool, size, reach, exact, picks, pools, large, books, left):
  +want : S.Want = S.AtLeast{reach, size}
  +first = S.first_of(most, picks)
  +some = S.join_picks(header, first, pools)
  +kept = Bool.and(exact, S.has_in(S.Exact{size}, pools))
  +more = Bool.or(Bool.not(S.is_none(H.empties(books))), S.has_room(pool, books))
  +all = S.has_in(want, S.join_all(header, pools))
  +same = Equal.cong(List<&2, S.Pool>, Bool, x => S.has_in(want, x), S.join_all(header, some), S.join_all(header, pools),
    picks_joined_first(header, first, pools))
  +refused = S.refused(S.alloc_small(header, room, most, pool, size, reach, exact, picks, S.Heap{pools, large, books, left}))
  Equal.trans(Bool, refused, all_miss(kept, S.has_in(want, pools), S.has_in(want, some), more, all),
    Bool.not(Bool.or(kept, Bool.or(more, all))),
    Equal.trans(Bool, refused,
      all_miss(kept, S.has_in(want, pools), S.has_in(want, some), more, S.has_in(want, S.join_all(header, some))),
      all_miss(kept, S.has_in(want, pools), S.has_in(want, some), more, all),
      each_try_in_turn(header, room, most, pool, size, reach, exact, picks, pools, large, books, left),
      Equal.cong(Bool, Bool, x => all_miss(kept, S.has_in(want, pools), S.has_in(want, some), more, x),
        S.has_in(want, S.join_all(header, some)), all, same)),
    only_the_last_try_counts(kept, S.has_in(want, pools), S.has_in(want, some), more, all,
      joined_pools_still_serve(header, reach, size, pools), some_still_serve(header, reach, size, some, pools, same)))

def S.a_request_is_served_when_it_has_a_place_and_only_then(shape, size, reach, exact, picks, heap):
  match shape heap:
    case S.Shape{+header, +room, +most, H.Shape{+pool, _, _}} S.Heap{+pools, +large, +books, +left}:
      refused_without_a_place(header, room, most, pool, size, reach, exact, picks, pools, large, books, left)

# What the heap says.

law sure_of_a_place:
  for +kept: Bool
  for +free: Bool
  for +more: Bool
  for +joined: Bool
  for +sure: {Bool.or(kept, Bool.or(free, more)) == True{} : Bool}
  for +brought: {brings(free, joined) == True{} : Bool}
  {Bool.not(Bool.or(kept, Bool.or(more, joined))) == False{} : Bool}

def sure_of_a_place(kept, free, more, joined, sure, brought):
  match kept free more:
    case True{} _ _: {==}
    case False{} _ True{}: {==}
    case False{} True{} False{}: Equal.cong(Bool, Bool, x => Bool.not(x), joined, True{}, brought)
    case False{} False{} False{}: O.not_both(Bool.not(joined), False{}, sure)

law not_sure_of_a_place:
  for +kept: Bool
  for +free: Bool
  for +more: Bool
  for +sure: {Bool.or(kept, Bool.or(free, more)) == False{} : Bool}
  {more == False{} : Bool}

def not_sure_of_a_place(kept, free, more, sure):
  match kept free:
    case False{} False{}: sure
    case False{} True{}: O.not_both(more, False{}, Equal.sym(Bool, True{}, False{}, sure))
    case True{} _: O.not_both(more, False{}, Equal.sym(Bool, True{}, False{}, sure))

law only_joining_is_left:
  for +exact: Bool
  for +kept: Bool
  for +more: Bool
  for +twice: Bool
  for +once: Bool
  for +no_kept: {kept == False{} : Bool}
  for +no_more: {more == False{} : Bool}
  for +same: {twice == once : Bool}
  {Bool.not(Bool.or(Bool.and(exact, kept), Bool.or(more, twice))) == Bool.not(once) : Bool}

def only_joining_is_left(exact, kept, more, twice, once, no_kept, no_more, same):
  match exact kept more:
    case _ True{} _: O.not_both(Bool.not(Bool.or(Bool.and(exact, True{}), Bool.or(more, twice))), Bool.not(once),
      Equal.sym(Bool, True{}, False{}, no_kept))
    case _ False{} True{}: O.not_both(Bool.not(Bool.or(Bool.and(exact, False{}), True{})), Bool.not(once),
      Equal.sym(Bool, True{}, False{}, no_more))
    case True{} False{} False{}: Equal.cong(Bool, Bool, x => Bool.not(x), twice, once, same)
    case False{} False{} False{}: Equal.cong(Bool, Bool, x => Bool.not(x), twice, once, same)

law what_it_says_is_what_it_does:
  for +sure: Bool
  for +header: Nat
  for +room: Nat
  for +most: Nat
  for +pool: Nat
  for +size: Nat
  for +reach: Nat
  for +exact: Bool
  for +picks: List<&2, S.Pick>
  for +pools: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +books: H.Books
  for +left: Nat
  for +told: {Bool.or(Bool.and(exact, S.has_in(S.Exact{size}, pools)),
    Bool.or(S.has_in(S.AtLeast{reach, size}, pools),
      Bool.or(Bool.not(S.is_none(H.empties(books))), S.has_room(pool, books)))) == sure : Bool}
  {S.refused(S.alloc_small(header, room, most, pool, size, reach, exact, picks,
    S.heap_of(S.say(sure, S.has_in(S.AtLeast{reach, size}, S.join_all(header, pools)), S.Heap{pools, large, books, left},
      S.Heap{S.join_all(header, pools), large, books, left})))) ==
    Bool.not(S.said(S.say(sure, S.has_in(S.AtLeast{reach, size}, S.join_all(header, pools)),
      S.Heap{pools, large, books, left}, S.Heap{S.join_all(header, pools), large, books, left}))) : Bool}

def what_it_says_is_what_it_does(sure, header, room, most, pool, size, reach, exact, picks, pools, large, books, left, told):
  match sure:
    case True{}:
      +kept = Bool.and(exact, S.has_in(S.Exact{size}, pools))
      +more = Bool.or(Bool.not(S.is_none(H.empties(books))), S.has_room(pool, books))
      +joined = S.has_in(S.AtLeast{reach, size}, S.join_all(header, pools))
      Equal.trans(Bool,
        S.refused(S.alloc_small(header, room, most, pool, size, reach, exact, picks, S.Heap{pools, large, books, left})),
        Bool.not(Bool.or(kept, Bool.or(more, joined))), False{},
        refused_without_a_place(header, room, most, pool, size, reach, exact, picks, pools, large, books, left),
        sure_of_a_place(kept, S.has_in(S.AtLeast{reach, size}, pools), more, joined, told,
          joined_pools_still_serve(header, reach, size, pools)))
    case False{}:
      +all = S.join_all(header, pools)
      +kept = S.has_in(S.Exact{size}, all)
      +more = Bool.or(Bool.not(S.is_none(H.empties(books))), S.has_room(pool, books))
      +once = S.has_in(S.AtLeast{reach, size}, all)
      +twice = S.has_in(S.AtLeast{reach, size}, S.join_all(header, all))
      Equal.trans(Bool,
        S.refused(S.alloc_small(header, room, most, pool, size, reach, exact, picks, S.Heap{all, large, books, left})),
        Bool.not(Bool.or(Bool.and(exact, kept), Bool.or(more, twice))), Bool.not(once),
        refused_without_a_place(header, room, most, pool, size, reach, exact, picks, all, large, books, left),
        only_joining_is_left(exact, kept, more, twice, once, joined_pools_have_no_kept_block(header, size, pools),
          not_sure_of_a_place(Bool.and(exact, S.has_in(S.Exact{size}, pools)), S.has_in(S.AtLeast{reach, size}, pools),
            more, told),
          Equal.cong(List<&2, S.Pool>, Bool, x => S.has_in(S.AtLeast{reach, size}, x), S.join_all(header, all), all,
            joining_twice_is_joining_once(header, pools))))

def S.a_heap_says_whether_it_serves_a_small_request(shape, size, reach, exact, picks, heap):
  match shape heap:
    case S.Shape{+header, +room, +most, H.Shape{+pool, _, _}} S.Heap{+pools, +large, +books, +left}:
      what_it_says_is_what_it_does(
        Bool.or(Bool.and(exact, S.has_in(S.Exact{size}, pools)),
          Bool.or(S.has_in(S.AtLeast{reach, size}, pools),
            Bool.or(Bool.not(S.is_none(H.empties(books))), S.has_room(pool, books)))), header, room, most, pool, size,
        reach, exact, picks, pools, large, books, left, {==})

law the_answer_is_whether_there_is_a_place:
  for +kept: Bool
  for +free: Bool
  for +more: Bool
  for +joined: Bool
  for +one: S.Heap
  for +two: S.Heap
  for +brought: {brings(free, joined) == True{} : Bool}
  {S.said(S.say(Bool.or(kept, Bool.or(free, more)), joined, one, two)) ==
    Bool.not(Bool.not(Bool.or(kept, Bool.or(more, joined)))) : Bool}

def the_answer_is_whether_there_is_a_place(kept, free, more, joined, one, two, brought):
  match kept free more joined:
    case True{} _ _ _: {==}
    case False{} True{} True{} _: {==}
    case False{} False{} True{} _: {==}
    case False{} True{} False{} True{}: {==}
    case False{} True{} False{} False{}: O.not_both(True{}, False{}, brought)
    case False{} False{} False{} True{}: {==}
    case False{} False{} False{} False{}: {==}

def S.a_heap_says_whether_it_would_serve_a_small_request(shape, size, reach, exact, picks, heap):
  match shape heap:
    case S.Shape{+header, +room, +most, H.Shape{+pool, +keep, +often}} S.Heap{+pools, +large, +books, +left}:
      +it : S.Heap = S.Heap{pools, large, books, left}
      +kept = Bool.and(exact, S.has_in(S.Exact{size}, pools))
      +more = Bool.or(Bool.not(S.is_none(H.empties(books))), S.has_room(pool, books))
      +joined = S.has_in(S.AtLeast{reach, size}, S.join_all(header, pools))
      +place = Bool.not(Bool.or(kept, Bool.or(more, joined)))
      +refused = S.refused(S.alloc_small(header, room, most, pool, size, reach, exact, picks, it))
      Equal.trans(Bool,
        S.said(S.places_small(S.Shape{header, room, most, H.Shape{pool, keep, often}}, size, reach, exact, it)),
        Bool.not(place), Bool.not(refused),
        the_answer_is_whether_there_is_a_place(kept, S.has_in(S.AtLeast{reach, size}, pools), more, joined, it,
          S.Heap{S.join_all(header, pools), large, books, left}, joined_pools_still_serve(header, reach, size, pools)),
        Equal.cong(Bool, Bool, x => Bool.not(x), place, refused,
          Equal.sym(Bool, refused, place,
            refused_without_a_place(header, room, most, pool, size, reach, exact, picks, pools, large, books, left))))

# An allocation that needs no pool takes none.

def length_or(placed: S.Placed, other: Nat) -> Nat:
  match placed:
    case S.Nowhere{}: other
    case S.Into{pools, _}: S.length(pools)

law one_more_pool_is_as_long:
  for +here: S.Tried
  for +onward: S.Placed
  for +live: Nat
  for +blocks: List<&2, L.Block>
  for +rest: List<&2, S.Pool>
  for +same: {length_or(onward, S.length(rest)) == S.length(rest) : Nat}
  {length_or(S.placed_or(here, live, blocks, rest, onward), 1n+S.length(rest)) == 1n+S.length(rest) : Nat}

def one_more_pool_is_as_long(here, onward, live, blocks, rest, same):
  match here onward:
    case S.Found{_} _: {==}
    case S.Missing{} S.Nowhere{}: {==}
    case S.Missing{} S.Into{+changed, _}: Equal.cong(Nat, Nat, x => 1n+x, S.length(changed), S.length(rest), same)

law a_try_takes_no_pool:
  for +header: Nat
  for +want: S.Want
  for +pools: List<&2, S.Pool>
  {length_or(S.try_pools(header, want, pools), S.length(pools)) == S.length(pools) : Nat}

def a_try_takes_no_pool(header, want, pools):
  match pools:
    case Nil{}: {==}
    case S.Pool{+live, +blocks} <> +rest:
      one_more_pool_is_as_long(S.try_blocks(header, want, blocks, Nil{}), S.try_pools(header, want, rest), live, blocks,
        rest, a_try_takes_no_pool(header, want, rest))

law a_try_if_takes_no_pool:
  for +asked: Bool
  for +placed: S.Placed
  for +count: Nat
  for +same: {length_or(placed, count) == count : Nat}
  {length_or(S.try_if(asked, placed), count) == count : Nat}

def a_try_if_takes_no_pool(asked, placed, count, same):
  match asked:
    case True{}: same
    case False{}: {==}

law a_join_takes_no_pool:
  for +header: Nat
  for +pools: List<&2, S.Pool>
  for +at: Nat
  for +place: Nat
  {S.length(S.join_one(header, pools, at, place)) == S.length(pools) : Nat}

def a_join_takes_no_pool(header, pools, at, place):
  match pools at:
    case Nil{} _: {==}
    case S.Pool{_, _} <> _ 0n: {==}
    case S.Pool{_, _} <> +rest 1n+ +n:
      Equal.cong(Nat, Nat, x => 1n+x, S.length(S.join_one(header, rest, n, place)), S.length(rest),
        a_join_takes_no_pool(header, rest, n, place))

law joins_take_no_pool:
  for +header: Nat
  for +picks: List<&2, S.Pick>
  for +pools: List<&2, S.Pool>
  {S.length(S.join_picks(header, picks, pools)) == S.length(pools) : Nat}

def joins_take_no_pool(header, picks, pools):
  match picks:
    case Nil{}: {==}
    case S.Pick{+at, +place} <> +rest:
      +next = S.join_one(header, pools, at, place)
      Equal.trans(Nat, S.length(S.join_picks(header, rest, next)), S.length(next), S.length(pools),
        joins_take_no_pool(header, rest, next), a_join_takes_no_pool(header, pools, at, place))

law using_an_empty_pool_takes_none:
  for +new: List<&2, L.Block>
  for +pools: List<&2, S.Pool>
  {S.length(S.reuse(new, pools)) == S.length(pools) : Nat}

def using_an_empty_pool_takes_none(new, pools):
  match pools:
    case Nil{}: {==}
    case S.Pool{0n, _} <> _: {==}
    case S.Pool{1n+_, _} <> +rest:
      Equal.cong(Nat, Nat, x => 1n+x, S.length(S.reuse(new, rest)), S.length(rest), using_an_empty_pool_takes_none(new, rest))

def pools_after(answer: S.Answer) -> Nat:
  S.length(S.pools_of(S.after(answer)))

law a_try_and_the_rest_take_no_pool:
  for +placed: S.Placed
  for +pool: Nat
  for +large: List<&2, Nat>
  for +books: H.Books
  for +left: Nat
  for +joined: Nat
  for +onward: S.Answer
  for +count: Nat
  for +one: {length_or(placed, count) == count : Nat}
  for +two: {pools_after(onward) == count : Nat}
  {pools_after(S.or_else(placed, pool, large, books, left, joined, onward)) == count : Nat}

def a_try_and_the_rest_take_no_pool(placed, pool, large, books, left, joined, onward, count, one, two):
  match placed:
    case S.Into{_, _}: one
    case S.Nowhere{}: two

law an_empty_pool_is_enough:
  for +count: Nat
  for +fits: Bool
  for +pool: Nat
  for +new: List<&2, L.Block>
  for +pools: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +books: H.Books
  for +left: Nat
  for +joined: Nat
  for +onward: S.Answer
  for +some: {Bool.not(S.is_none(count)) == True{} : Bool}
  {pools_after(S.grow_or(count, fits, pool, new, pools, large, books, left, joined, onward)) == S.length(pools) : Nat}

def an_empty_pool_is_enough(count, fits, pool, new, pools, large, books, left, joined, onward, some):
  match count:
    case 1n+_: using_an_empty_pool_takes_none(new, pools)
    case 0n:
      Equal.cong(Bool, Nat, x => H.pick(x, S.length(pools),
        pools_after(S.grow_or(0n, fits, pool, new, pools, large, books, left, joined, onward))), False{}, True{}, some)

law the_other_one:
  for +a: Bool
  for +b: Bool
  for +either: {Bool.or(a, b) == True{} : Bool}
  for +not_b: {b == False{} : Bool}
  {a == True{} : Bool}

def the_other_one(a, b, either, not_b):
  match a:
    case True{}: {==}
    case False{}: O.not_both(False{}, True{}, Equal.trans(Bool, False{}, b, True{}, Equal.sym(Bool, b, False{}, not_b), either))

law joining_first_takes_no_pool:
  for +placed: S.Placed
  for +there: Bool
  for +count: Nat
  for +fits: Bool
  for +pool: Nat
  for +new: List<&2, L.Block>
  for +pools: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +books: H.Books
  for +left: Nat
  for +joined: Nat
  for +onward: S.Answer
  for +told: {placed_at(placed) == there : Bool}
  for +long: {length_or(placed, S.length(pools)) == S.length(pools) : Nat}
  for +enough: {Bool.or(Bool.not(S.is_none(count)), there) == True{} : Bool}
  {pools_after(S.or_else(placed, pool, large, books, left, joined,
    S.grow_or(count, fits, pool, new, pools, large, books, left, joined, onward))) == S.length(pools) : Nat}

def joining_first_takes_no_pool(placed, there, count, fits, pool, new, pools, large, books, left, joined, onward, told, long,
  enough):
  match placed:
    case S.Into{_, _}: long
    case S.Nowhere{}:
      an_empty_pool_is_enough(count, fits, pool, new, pools, large, books, left, joined, onward,
        the_other_one(Bool.not(S.is_none(count)), there, enough, Equal.sym(Bool, False{}, there, told)))

def S.a_heap_takes_a_pool_only_when_it_must(shape, size, reach, exact, picks, heap, enough):
  match shape heap:
    case S.Shape{+header, +room, +most, H.Shape{+pool, _, _}} S.Heap{+pools, +large, +books, +left}:
      +want : S.Want = S.AtLeast{reach, size}
      +first = S.first_of(most, picks)
      +count = S.how_many(first)
      +some = S.join_picks(header, first, pools)
      +new = L.cut(header, Nil{}, size, room, Nil{})
      +third = S.join_first(header, pool, want, new, some, count, large, books, left)
      a_try_and_the_rest_take_no_pool(S.try_if(exact, S.try_pools(header, S.Exact{size}, pools)), pool, large, books, left,
        0n, S.or_else(S.try_pools(header, want, pools), pool, large, books, left, 0n, third), S.length(pools),
        a_try_if_takes_no_pool(exact, S.try_pools(header, S.Exact{size}, pools), S.length(pools),
          a_try_takes_no_pool(header, S.Exact{size}, pools)),
        a_try_and_the_rest_take_no_pool(S.try_pools(header, want, pools), pool, large, books, left, 0n, third,
          S.length(pools), a_try_takes_no_pool(header, want, pools),
          Equal.trans(Nat, pools_after(third), S.length(some), S.length(pools),
            joining_first_takes_no_pool(S.try_pools(header, want, some), S.has_in(want, some), H.empties(books),
              S.has_room(pool, books), pool, new, some, large, books, left, count,
              S.last_try(header, pool, want, some, large, books, left), a_heap_finds_what_is_there(header, want, some),
              a_try_takes_no_pool(header, want, some), enough), joins_take_no_pool(header, first, pools))))

# An allocation that is served without the last try joins few blocks.

law the_first_are_few:
  for +most: Nat
  for +picks: List<&2, S.Pick>
  {Nat.is_le(S.how_many(S.first_of(most, picks)), most) == True{} : Bool}

def the_first_are_few(most, picks):
  match most picks:
    case 0n _: {==}
    case 1n+_ Nil{}: {==}
    case 1n+ +n _ <> +rest: the_first_are_few(n, rest)

law a_try_joins_few:
  for +placed: S.Placed
  for +pool: Nat
  for +large: List<&2, Nat>
  for +books: H.Books
  for +left: Nat
  for +joined: Nat
  for +onward: S.Answer
  for +most: Nat
  for +one: {Nat.is_le(joined, most) == True{} : Bool}
  for +two: {Nat.is_le(S.joins(onward), most) == True{} : Bool}
  {Nat.is_le(S.joins(S.or_else(placed, pool, large, books, left, joined, onward)), most) == True{} : Bool}

def a_try_joins_few(placed, pool, large, books, left, joined, onward, most, one, two):
  match placed:
    case S.Into{_, _}: one
    case S.Nowhere{}: two

law growing_joins_few:
  for +count: Nat
  for +fits: Bool
  for +pool: Nat
  for +new: List<&2, L.Block>
  for +pools: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +books: H.Books
  for +left: Nat
  for +joined: Nat
  for +onward: S.Answer
  for +most: Nat
  for +one: {Nat.is_le(joined, most) == True{} : Bool}
  for +can: {Bool.or(Bool.not(S.is_none(count)), fits) == True{} : Bool}
  {Nat.is_le(S.joins(S.grow_or(count, fits, pool, new, pools, large, books, left, joined, onward)), most) == True{} : Bool}

def growing_joins_few(count, fits, pool, new, pools, large, books, left, joined, onward, most, one, can):
  match count fits:
    case 1n+_ _: one
    case 0n True{}: one
    case 0n False{}: O.not_both(Nat.is_le(S.joins(onward), most), True{}, can)

def S.an_allocation_joins_few_blocks_unless_it_would_be_refused(shape, size, reach, exact, picks, heap, pool):
  match shape heap:
    case S.Shape{+header, +room, +most, H.Shape{+len, _, _}} S.Heap{+pools, +large, +books, +left}:
      +want : S.Want = S.AtLeast{reach, size}
      +first = S.first_of(most, picks)
      +count = S.how_many(first)
      +some = S.join_picks(header, first, pools)
      +new = L.cut(header, Nil{}, size, room, Nil{})
      +last = S.last_try(header, len, want, some, large, books, left)
      +third = S.join_first(header, len, want, new, some, count, large, books, left)
      a_try_joins_few(S.try_if(exact, S.try_pools(header, S.Exact{size}, pools)), len, large, books, left, 0n,
        S.or_else(S.try_pools(header, want, pools), len, large, books, left, 0n, third), most, O.least(most),
        a_try_joins_few(S.try_pools(header, want, pools), len, large, books, left, 0n, third, most, O.least(most),
          a_try_joins_few(S.try_pools(header, want, some), len, large, books, left, count,
            S.grow_or(H.empties(books), S.has_room(len, books), len, new, some, large, books, left, count, last), most,
            the_first_are_few(most, picks),
            growing_joins_few(H.empties(books), S.has_room(len, books), len, new, some, large, books, left, count, last,
              most, the_first_are_few(most, picks), pool))))

# The block an allocation takes.

def kept_if(yes: Bool, size: Nat) -> List<&2, L.Block>:
  match yes:
    case True{}: [L.Kept{size}]
    case False{}: Nil{}

def used_if(yes: Bool, size: Nat) -> List<&2, L.Block>:
  match yes:
    case True{}: [L.Used{size}]
    case False{}: Nil{}

law the_first_kept_block_has_the_size:
  for +same: Bool
  for +size: Nat
  for +bytes: Nat
  for +rest: List<&2, L.Block>
  for +told: {Nat.is_eq(bytes, size) == same : Bool}
  for +later: {S.block_at(rest, S.found_at(S.Exact{size}, rest)) == kept_if(S.has(S.Exact{size}, rest), size) :
    List<&2, L.Block>}
  {S.block_at(L.Kept{bytes} <> rest, H.pick(same, 0n, 1n+S.found_at(S.Exact{size}, rest))) ==
    kept_if(Bool.or(same, S.has(S.Exact{size}, rest)), size) : List<&2, L.Block>}

def the_first_kept_block_has_the_size(same, size, bytes, rest, told, later):
  match same:
    case True{}:
      Equal.cong(Nat, List<&2, L.Block>, x => [L.Kept{x}], bytes, size, K.equal_means_the_same(bytes, size, told))
    case False{}: later

law the_block_found_was_kept:
  for +size: Nat
  for +blocks: List<&2, L.Block>
  {S.block_at(blocks, S.found_at(S.Exact{size}, blocks)) == kept_if(S.has(S.Exact{size}, blocks), size) :
    List<&2, L.Block>}

def the_block_found_was_kept(size, blocks):
  match blocks:
    case Nil{}: {==}
    case L.Free{_} <> +rest: the_block_found_was_kept(size, rest)
    case L.Used{_} <> +rest: the_block_found_was_kept(size, rest)
    case L.Kept{+bytes} <> +rest:
      the_first_kept_block_has_the_size(Nat.is_eq(bytes, size), size, bytes, rest, {==}, the_block_found_was_kept(size, rest))

def S.a_block_taken_was_kept_at_its_size(size, blocks, one):
  Equal.trans(List<&2, L.Block>, S.block_at(blocks, S.found_at(S.Exact{size}, blocks)),
    kept_if(S.has(S.Exact{size}, blocks), size), [L.Kept{size}], the_block_found_was_kept(size, blocks),
    Equal.cong(Bool, List<&2, L.Block>, x => kept_if(x, size), S.has(S.Exact{size}, blocks), True{}, one))

law past_the_earlier_blocks:
  for +before: List<&2, L.Block>
  for +after: List<&2, L.Block>
  for +place: Nat
  {S.block_at(L.whole(before, after), Nat.add(L.length(before), place)) == S.block_at(after, place) : List<&2, L.Block>}

def past_the_earlier_blocks(before, after, place):
  match before:
    case Nil{}: {==}
    case +block <> +rest:
      %O.add_after(L.length(rest), place) : {
        S.block_at(L.whole(rest, block <> after), _) == S.block_at(after, place) : List<&2, L.Block>}
      past_the_earlier_blocks(rest, block <> after, 1n+place)

law the_first_kept_block_is_in_use:
  for +same: Bool
  for +header: Nat
  for +size: Nat
  for +bytes: Nat
  for +rest: List<&2, L.Block>
  for +before: List<&2, L.Block>
  for +told: {Nat.is_eq(bytes, size) == same : Bool}
  for +later: {S.block_at(S.found_in(S.try_blocks(header, S.Exact{size}, rest, L.Kept{bytes} <> before)),
    Nat.add(L.length(before), 1n+S.found_at(S.Exact{size}, rest))) == used_if(S.has(S.Exact{size}, rest), size) :
    List<&2, L.Block>}
  {S.block_at(S.found_in(S.found_or(same, L.whole(before, L.Used{bytes} <> rest),
      S.try_blocks(header, S.Exact{size}, rest, L.Kept{bytes} <> before))),
    Nat.add(L.length(before), H.pick(same, 0n, 1n+S.found_at(S.Exact{size}, rest)))) ==
    used_if(Bool.or(same, S.has(S.Exact{size}, rest)), size) : List<&2, L.Block>}

def the_first_kept_block_is_in_use(same, header, size, bytes, rest, before, told, later):
  match same:
    case True{}:
      Equal.trans(List<&2, L.Block>, S.block_at(L.whole(before, L.Used{bytes} <> rest), Nat.add(L.length(before), 0n)),
        [L.Used{bytes}], [L.Used{size}], past_the_earlier_blocks(before, L.Used{bytes} <> rest, 0n),
        Equal.cong(Nat, List<&2, L.Block>, x => [L.Used{x}], bytes, size, K.equal_means_the_same(bytes, size, told)))
    case False{}: later

law one_place_on:
  for +header: Nat
  for +size: Nat
  for +block: L.Block
  for +rest: List<&2, L.Block>
  for +before: List<&2, L.Block>
  for +later: {S.block_at(S.found_in(S.try_blocks(header, S.Exact{size}, rest, block <> before)),
    1n+Nat.add(L.length(before), S.found_at(S.Exact{size}, rest))) == used_if(S.has(S.Exact{size}, rest), size) :
    List<&2, L.Block>}
  {S.block_at(S.found_in(S.try_blocks(header, S.Exact{size}, rest, block <> before)),
    Nat.add(L.length(before), 1n+S.found_at(S.Exact{size}, rest))) == used_if(S.has(S.Exact{size}, rest), size) :
    List<&2, L.Block>}

def one_place_on(header, size, block, rest, before, later):
  %Equal.sym(Nat, Nat.add(L.length(before), 1n+S.found_at(S.Exact{size}, rest)),
    1n+Nat.add(L.length(before), S.found_at(S.Exact{size}, rest)),
    O.add_after(L.length(before), S.found_at(S.Exact{size}, rest))) : {
    S.block_at(S.found_in(S.try_blocks(header, S.Exact{size}, rest, block <> before)), _) ==
      used_if(S.has(S.Exact{size}, rest), size) : List<&2, L.Block>}
  later

law the_block_found_is_in_use:
  for +header: Nat
  for +size: Nat
  for +after: List<&2, L.Block>
  for +before: List<&2, L.Block>
  {S.block_at(S.found_in(S.try_blocks(header, S.Exact{size}, after, before)),
    Nat.add(L.length(before), S.found_at(S.Exact{size}, after))) == used_if(S.has(S.Exact{size}, after), size) :
    List<&2, L.Block>}

def the_block_found_is_in_use(header, size, after, before):
  match after:
    case Nil{}: {==}
    case L.Free{+bytes} <> +rest:
      one_place_on(header, size, L.Free{bytes}, rest, before,
        the_block_found_is_in_use(header, size, rest, L.Free{bytes} <> before))
    case L.Used{+bytes} <> +rest:
      one_place_on(header, size, L.Used{bytes}, rest, before,
        the_block_found_is_in_use(header, size, rest, L.Used{bytes} <> before))
    case L.Kept{+bytes} <> +rest:
      the_first_kept_block_is_in_use(Nat.is_eq(bytes, size), header, size, bytes, rest, before, {==},
        one_place_on(header, size, L.Kept{bytes}, rest, before,
          the_block_found_is_in_use(header, size, rest, L.Kept{bytes} <> before)))

def S.a_block_taken_is_in_use(header, size, blocks, one):
  Equal.trans(List<&2, L.Block>, S.block_at(S.taken(header, size, blocks), S.found_at(S.Exact{size}, blocks)),
    used_if(S.has(S.Exact{size}, blocks), size), [L.Used{size}], the_block_found_is_in_use(header, size, blocks, Nil{}),
    Equal.cong(Bool, List<&2, L.Block>, x => used_if(x, size), S.has(S.Exact{size}, blocks), True{}, one))

def is_kept(blocks: List<&2, L.Block>) -> Bool:
  match blocks:
    case Nil{}: False{}
    case L.Kept{_} <> _: True{}
    case L.Free{_} <> _: False{}
    case L.Used{_} <> _: False{}

law two_places_when:
  for +same: Bool
  for +blocks: List<&2, L.Block>
  for +one: Nat
  for +two: Nat
  for +size: Nat
  for +told: {Nat.is_eq(one, two) == same : Bool}
  for +kept: {S.block_at(blocks, one) == [L.Kept{size}] : List<&2, L.Block>}
  for +used: {S.block_at(blocks, two) == [L.Used{size}] : List<&2, L.Block>}
  {same == False{} : Bool}

def two_places_when(same, blocks, one, two, size, told, kept, used):
  match same:
    case False{}: {==}
    case True{}:
      Equal.cong(List<&2, L.Block>, Bool, x => is_kept(x), [L.Kept{size}], [L.Used{size}],
        Equal.trans(List<&2, L.Block>, [L.Kept{size}], S.block_at(blocks, one), [L.Used{size}],
          Equal.sym(List<&2, L.Block>, S.block_at(blocks, one), [L.Kept{size}], kept),
          Equal.trans(List<&2, L.Block>, S.block_at(blocks, one), S.block_at(blocks, two), [L.Used{size}],
            Equal.cong(Nat, List<&2, L.Block>, x => S.block_at(blocks, x), one, two, K.equal_means_the_same(one, two, told)),
            used)))

def S.no_block_is_taken_twice(header, size, blocks, one, two):
  +after = S.taken(header, size, blocks)
  +here = S.found_at(S.Exact{size}, after)
  +there = S.found_at(S.Exact{size}, blocks)
  two_places_when(Nat.is_eq(here, there), after, here, there, size, {==},
    S.a_block_taken_was_kept_at_its_size(size, after, two), S.a_block_taken_is_in_use(header, size, blocks, one))

def S.a_heap_that_places_two_requests_serves_both(shape, size, reach, exact, picks, next_size, next_reach, next_exact,
    next_picks, heap):
  +first : S.Step = S.Small{size, reach, exact, picks}
  +served : S.Heap = S.after(S.step(shape, first, heap))
  +one : Bool = S.said(S.places_small(shape, size, reach, exact, heap))
  +two : Bool = S.said(S.places_small(shape, next_size, next_reach, next_exact, served))
  +does : Bool = Bool.not(S.refused(S.step(shape, first, heap)))
  +then : Bool = Bool.not(S.refused(S.step(shape, S.Small{next_size, next_reach, next_exact, next_picks}, served)))
  Equal.trans(Bool, Bool.and(one, two), Bool.and(does, two), Bool.and(does, then),
    Equal.cong(Bool, Bool, x => Bool.and(x, two), one, does,
      S.a_heap_says_whether_it_would_serve_a_small_request(shape, size, reach, exact, picks, heap)),
    Equal.cong(Bool, Bool, x => Bool.and(does, x), two, then,
      S.a_heap_says_whether_it_would_serve_a_small_request(shape, next_size, next_reach, next_exact, next_picks, served)))

def S.two_places_asked_of_one_heap_can_be_one_place():
  {==}
