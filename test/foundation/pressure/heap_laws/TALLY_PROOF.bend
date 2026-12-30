import Base
import ./LAWS.bend as L
import ./HOLD.bend as H
import ./SERVE.bend as S
import ./HOLD_PROOF.bend as P
import ./RESIZE_PROOF.bend as Resize
import ./ORDER.bend as O

# The bytes in use and the empty pools, as the books say and as the pools say.
def said(+books: H.Books) -> List<&2, Nat>:
  [H.used(books), H.empties(books)]

def counts(+pools: List<&2, S.Pool>) -> List<&2, Nat>:
  [S.in_use(pools), S.unused(pools)]

def bytes_of(+pool: Nat, busy: Nat, +rest: Nat) -> Nat:
  Nat.add(Nat.mul(busy, pool), rest)

def first(pair: List<&2, Nat>) -> Nat:
  match pair:
    case Nil{}: 0n
    case one <> _: one

def second(pair: List<&2, Nat>) -> Nat:
  match pair:
    case Nil{}: 0n
    case _ <> rest: first(rest)

law one_pair:
  for +a: Nat
  for +b: Nat
  for +c: Nat
  for +d: Nat
  for +one: {a == c : Nat}
  for +two: {b == d : Nat}
  {[a, b] == [c, d] : List<&2, Nat>}

def one_pair(a, b, c, d, one, two):
  Equal.trans(List<&2, Nat>, [a, b], [c, b], [c, d], Equal.cong(Nat, List<&2, Nat>, x => [x, b], a, c, one),
    Equal.cong(Nat, List<&2, Nat>, x => [c, x], b, d, two))

law one_of_a_pair:
  for +a: Nat
  for +b: Nat
  for +c: Nat
  for +d: Nat
  for +same: {[a, b] == [c, d] : List<&2, Nat>}
  {a == c : Nat}

def one_of_a_pair(a, b, c, d, same): Equal.cong(List<&2, Nat>, Nat, x => first(x), [a, b], [c, d], same)

law two_of_a_pair:
  for +a: Nat
  for +b: Nat
  for +c: Nat
  for +d: Nat
  for +same: {[a, b] == [c, d] : List<&2, Nat>}
  {b == d : Nat}

def two_of_a_pair(a, b, c, d, same): Equal.cong(List<&2, Nat>, Nat, x => second(x), [a, b], [c, d], same)

# One more, when something happened.
def up(yes: Bool, count: Nat) -> Nat:
  match yes:
    case True{}: 1n+count
    case False{}: count

law up_past_one:
  for +yes: Bool
  for +count: Nat
  {1n+up(yes, count) == up(yes, 1n+count) : Nat}

def up_past_one(yes, count):
  match yes:
    case True{}: {==}
    case False{}: {==}

def less_one(count: Nat) -> Nat:
  match count:
    case 0n: 0n
    case 1n+n: n

law one_less_each:
  for +a: Nat
  for +b: Nat
  for +same: {1n+a == 1n+b : Nat}
  {a == b : Nat}

def one_less_each(a, b, same): Equal.cong(Nat, Nat, x => less_one(x), 1n+a, 1n+b, same)

law not_none:
  for +a: Nat
  for +b: Nat
  for +count: Nat
  for +same: {0n == 1n+count : Nat}
  {a == b : Nat}

def not_none(a, b, count, same):
  Equal.cong(Bool, Nat, x => H.pick(x, b, a), False{}, True{},
    Equal.sym(Bool, True{}, False{}, Equal.cong(Nat, Bool, x => S.is_none(x), 0n, 1n+count, same)))

def first_up(+pair: List<&2, Nat>) -> List<&2, Nat>:
  [1n+first(pair), second(pair)]

def second_up(+pair: List<&2, Nat>) -> List<&2, Nat>:
  [first(pair), 1n+second(pair)]

# One more pool of the same kind in front of two lists.
law a_pool_in_front:
  for +live: Nat
  for +one: List<&2, L.Block>
  for +two: List<&2, L.Block>
  for +a: List<&2, S.Pool>
  for +b: List<&2, S.Pool>
  for +same: {counts(a) == counts(b) : List<&2, Nat>}
  {counts(S.Pool{live, one} <> a) == counts(S.Pool{live, two} <> b) : List<&2, Nat>}

def a_pool_in_front(live, one, two, a, b, same):
  match live:
    case 0n:
      Equal.cong(List<&2, Nat>, List<&2, Nat>, x => second_up(x), counts(a), counts(b), same)
    case 1n+_:
      Equal.cong(List<&2, Nat>, List<&2, Nat>, x => first_up(x), counts(a), counts(b), same)

law a_join_moves_no_pool:
  for +header: Nat
  for +pools: List<&2, S.Pool>
  for +at: Nat
  for +place: Nat
  {counts(S.join_one(header, pools, at, place)) == counts(pools) : List<&2, Nat>}

def a_join_moves_no_pool(header, pools, at, place):
  match pools at:
    case Nil{} _: {==}
    case S.Pool{+live, +blocks} <> +rest 0n:
      a_pool_in_front(live, L.act_at(header, blocks, Nil{}, place, L.Join{}), blocks, rest, rest, {==})
    case S.Pool{+live, +blocks} <> +rest 1n+ +n:
      a_pool_in_front(live, blocks, blocks, S.join_one(header, rest, n, place), rest,
        a_join_moves_no_pool(header, rest, n, place))

law joins_move_no_pool:
  for +header: Nat
  for +picks: List<&2, S.Pick>
  for +pools: List<&2, S.Pool>
  {counts(S.join_picks(header, picks, pools)) == counts(pools) : List<&2, Nat>}

def joins_move_no_pool(header, picks, pools):
  match picks:
    case Nil{}: {==}
    case S.Pick{+at, +place} <> +rest:
      +next = S.join_one(header, pools, at, place)
      Equal.trans(List<&2, Nat>, counts(S.join_picks(header, rest, next)), counts(next), counts(pools),
        joins_move_no_pool(header, rest, next), a_join_moves_no_pool(header, pools, at, place))

law joining_all_moves_no_pool:
  for +header: Nat
  for +pools: List<&2, S.Pool>
  {counts(S.join_all(header, pools)) == counts(pools) : List<&2, Nat>}

def joining_all_moves_no_pool(header, pools):
  match pools:
    case Nil{}: {==}
    case S.Pool{+live, +blocks} <> +rest:
      a_pool_in_front(live, L.joined(header, blocks), blocks, S.join_all(header, rest), rest,
        joining_all_moves_no_pool(header, rest))

law a_resize_moves_no_pool:
  for +header: Nat
  for +pools: List<&2, S.Pool>
  for +at: Nat
  for +place: Nat
  for +size: Nat
  {counts(S.resize_in(header, pools, at, place, size)) == counts(pools) : List<&2, Nat>}

def a_resize_moves_no_pool(header, pools, at, place, size):
  match pools at:
    case Nil{} _: {==}
    case S.Pool{+live, +blocks} <> +rest 0n:
      a_pool_in_front(live, L.act_at(header, blocks, Nil{}, place, L.Resize{size}), blocks, rest, rest, {==})
    case S.Pool{+live, +blocks} <> +rest 1n+ +n:
      a_pool_in_front(live, blocks, blocks, S.resize_in(header, rest, n, place, size), rest,
        a_resize_moves_no_pool(header, rest, n, place, size))

# A block used in an empty pool moves that pool to the ones in use.
def after_use(placed: S.Placed) -> List<&2, Nat>:
  match placed:
    case S.Nowhere{}: Nil{}
    case S.Into{+pools, +opened}: [S.in_use(pools), up(opened, S.unused(pools))]

def before_use(placed: S.Placed, +pools: List<&2, S.Pool>) -> List<&2, Nat>:
  match placed:
    case S.Nowhere{}: Nil{}
    case S.Into{_, +opened}: [up(opened, S.in_use(pools)), S.unused(pools)]

law a_use_in_this_pool:
  for +live: Nat
  for +one: List<&2, L.Block>
  for +two: List<&2, L.Block>
  for +rest: List<&2, S.Pool>
  {after_use(S.Into{S.Pool{1n+live, one} <> rest, S.is_none(live)}) ==
    before_use(S.Into{S.Pool{1n+live, one} <> rest, S.is_none(live)}, S.Pool{live, two} <> rest) : List<&2, Nat>}

def a_use_in_this_pool(live, one, two, rest):
  match live:
    case 0n: {==}
    case 1n+_: {==}

law a_use_in_a_later_pool:
  for +live: Nat
  for +blocks: List<&2, L.Block>
  for +changed: List<&2, S.Pool>
  for +opened: Bool
  for +rest: List<&2, S.Pool>
  for +later: {[S.in_use(changed), up(opened, S.unused(changed))] == [up(opened, S.in_use(rest)), S.unused(rest)] :
    List<&2, Nat>}
  {[S.in_use(S.Pool{live, blocks} <> changed), up(opened, S.unused(S.Pool{live, blocks} <> changed))] ==
    [up(opened, S.in_use(S.Pool{live, blocks} <> rest)), S.unused(S.Pool{live, blocks} <> rest)] : List<&2, Nat>}

def a_use_in_a_later_pool(live, blocks, changed, opened, rest, later):
  match live:
    case 0n:
      %up_past_one(opened, S.unused(changed)) : {[S.in_use(changed), _] ==
        [up(opened, S.in_use(rest)), 1n+S.unused(rest)] : List<&2, Nat>}
      Equal.cong(List<&2, Nat>, List<&2, Nat>, x => second_up(x), [S.in_use(changed), up(opened, S.unused(changed))],
        [up(opened, S.in_use(rest)), S.unused(rest)], later)
    case 1n+_:
      %up_past_one(opened, S.in_use(rest)) : {[1n+S.in_use(changed), up(opened, S.unused(changed))] ==
        [_, S.unused(rest)] : List<&2, Nat>}
      Equal.cong(List<&2, Nat>, List<&2, Nat>, x => first_up(x), [S.in_use(changed), up(opened, S.unused(changed))],
        [up(opened, S.in_use(rest)), S.unused(rest)], later)

law a_use_in_either:
  for +here: S.Tried
  for +onward: S.Placed
  for +live: Nat
  for +blocks: List<&2, L.Block>
  for +rest: List<&2, S.Pool>
  for +later: {after_use(onward) == before_use(onward, rest) : List<&2, Nat>}
  {after_use(S.placed_or(here, live, blocks, rest, onward)) ==
    before_use(S.placed_or(here, live, blocks, rest, onward), S.Pool{live, blocks} <> rest) : List<&2, Nat>}

def a_use_in_either(here, onward, live, blocks, rest, later):
  match here onward:
    case S.Found{+changed} _: a_use_in_this_pool(live, changed, blocks, rest)
    case S.Missing{} S.Nowhere{}: {==}
    case S.Missing{} S.Into{+changed, +opened}: a_use_in_a_later_pool(live, blocks, changed, opened, rest, later)

law a_try_moves_one_pool:
  for +header: Nat
  for +want: S.Want
  for +pools: List<&2, S.Pool>
  {after_use(S.try_pools(header, want, pools)) == before_use(S.try_pools(header, want, pools), pools) : List<&2, Nat>}

def a_try_moves_one_pool(header, want, pools):
  match pools:
    case Nil{}: {==}
    case S.Pool{+live, +blocks} <> +rest:
      a_use_in_either(S.try_blocks(header, want, blocks, Nil{}), S.try_pools(header, want, rest), live, blocks, rest,
        a_try_moves_one_pool(header, want, rest))

law a_try_if_moves_one_pool:
  for +asked: Bool
  for +placed: S.Placed
  for +pools: List<&2, S.Pool>
  for +before: {after_use(placed) == before_use(placed, pools) : List<&2, Nat>}
  {after_use(S.try_if(asked, placed)) == before_use(S.try_if(asked, placed), pools) : List<&2, Nat>}

def a_try_if_moves_one_pool(asked, placed, pools, before):
  match asked:
    case True{}: before
    case False{}: {==}

law an_empty_pool_used_again:
  for +new: List<&2, L.Block>
  for +count: Nat
  for +pools: List<&2, S.Pool>
  for +some: {1n+count == S.unused(pools) : Nat}
  {[S.in_use(S.reuse(new, pools)), 1n+S.unused(S.reuse(new, pools))] == [1n+S.in_use(pools), S.unused(pools)] :
    List<&2, Nat>}

def an_empty_pool_used_again(new, count, pools, some):
  match pools:
    case Nil{}:
      one_pair(0n, 1n, 1n, 0n, not_none(0n, 1n, count, Equal.sym(Nat, 1n+count, 0n, some)),
        not_none(1n, 0n, count, Equal.sym(Nat, 1n+count, 0n, some)))
    case S.Pool{0n, _} <> _: {==}
    case S.Pool{1n+ +live, +blocks} <> +rest:
      a_use_in_a_later_pool(1n+live, blocks, S.reuse(new, rest), True{}, rest, an_empty_pool_used_again(new, count, rest, some))

# The books follow a pool that gets its first block.
law one_more_pool_in_use:
  for +pool: Nat
  for +busy: Nat
  for +rest: Nat
  {Nat.add(bytes_of(pool, busy, rest), pool) == bytes_of(pool, 1n+busy, rest) : Nat}

def one_more_pool_in_use(pool, busy, rest):
  +all = Nat.mul(busy, pool)
  Equal.trans(Nat, Nat.add(Nat.add(all, rest), pool), Nat.add(pool, Nat.add(all, rest)), Nat.add(Nat.add(pool, all), rest),
    O.sum_commutes(Nat.add(all, rest), pool),
    Equal.sym(Nat, Nat.add(Nat.add(pool, all), rest), Nat.add(pool, Nat.add(all, rest)), O.sum_associates(pool, all, rest)))

law one_more_pool_counted:
  for +pool: Nat
  for +bytes: Nat
  for +busy: Nat
  for +now: Nat
  for +rest: Nat
  for +was: {bytes == bytes_of(pool, busy, rest) : Nat}
  for +more: {now == 1n+busy : Nat}
  {Nat.add(bytes, pool) == bytes_of(pool, now, rest) : Nat}

def one_more_pool_counted(pool, bytes, busy, now, rest, was, more):
  %Equal.sym(Nat, now, 1n+busy, more) : {Nat.add(bytes, pool) == bytes_of(pool, _, rest) : Nat}
  Equal.trans(Nat, Nat.add(bytes, pool), Nat.add(bytes_of(pool, busy, rest), pool), bytes_of(pool, 1n+busy, rest),
    Equal.cong(Nat, Nat, x => Nat.add(x, pool), bytes, bytes_of(pool, busy, rest), was),
    one_more_pool_in_use(pool, busy, rest))

law an_open_is_counted:
  for +pool: Nat
  for +rest: Nat
  for +busy: Nat
  for +none: Nat
  for +busy_now: Nat
  for +none_now: Nat
  for +books: H.Books
  for +before: {said(books) == [bytes_of(pool, busy, rest), none] : List<&2, Nat>}
  for +moved: {[busy_now, 1n+none_now] == [1n+busy, none] : List<&2, Nat>}
  {said(H.open(pool, books)) == [bytes_of(pool, busy_now, rest), none_now] : List<&2, Nat>}

def an_open_is_counted(pool, rest, busy, none, busy_now, none_now, books, before, moved):
  match books:
    case H.Books{+bytes, 0n, _, _}:
      +clash = Equal.trans(Nat, 0n, none, 1n+none_now, two_of_a_pair(bytes, 0n, bytes_of(pool, busy, rest), none, before),
        Equal.sym(Nat, 1n+none_now, none, two_of_a_pair(busy_now, 1n+none_now, 1n+busy, none, moved)))
      one_pair(bytes, 0n, bytes_of(pool, busy_now, rest), none_now,
        not_none(bytes, bytes_of(pool, busy_now, rest), none_now, clash), not_none(0n, none_now, none_now, clash))
    case H.Books{+bytes, 1n+ +count, _, _}:
      one_pair(Nat.add(bytes, pool), count, bytes_of(pool, busy_now, rest), none_now,
        one_more_pool_counted(pool, bytes, busy, busy_now, rest,
          one_of_a_pair(bytes, 1n+count, bytes_of(pool, busy, rest), none, before),
          one_of_a_pair(busy_now, 1n+none_now, 1n+busy, none, moved)),
        one_less_each(count, none_now,
          Equal.trans(Nat, 1n+count, none, 1n+none_now,
            two_of_a_pair(bytes, 1n+count, bytes_of(pool, busy, rest), none, before),
            Equal.sym(Nat, 1n+none_now, none, two_of_a_pair(busy_now, 1n+none_now, 1n+busy, none, moved)))))

# What the books must say of these pools and large blocks.
def real(+pool: Nat, +pools: List<&2, S.Pool>, large: List<&2, Nat>) -> List<&2, Nat>:
  [bytes_of(pool, S.in_use(pools), S.sum(large)), S.unused(pools)]

def real_of(+pool: Nat, heap: S.Heap) -> List<&2, Nat>:
  match heap:
    case S.Heap{pools, large, _, _}: real(pool, pools, large)

def balanced(+pool: Nat, +heap: S.Heap) -> Data:
  {said(S.books_of(heap)) == real_of(pool, heap) : List<&2, Nat>}

law other_pools_in_the_same_state:
  for +pool: Nat
  for +one: List<&2, S.Pool>
  for +two: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +books: H.Books
  for +same: {counts(two) == counts(one) : List<&2, Nat>}
  for +before: {said(books) == real(pool, one, large) : List<&2, Nat>}
  {said(books) == real(pool, two, large) : List<&2, Nat>}

def other_pools_in_the_same_state(pool, one, two, large, books, same, before):
  Equal.trans(List<&2, Nat>, said(books), real(pool, one, large), real(pool, two, large), before,
    Equal.cong(List<&2, Nat>, List<&2, Nat>, x => [bytes_of(pool, first(x), S.sum(large)), second(x)], counts(one), counts(two),
      Equal.sym(List<&2, Nat>, counts(two), counts(one), same)))

law a_use_is_counted:
  for +opened: Bool
  for +pool: Nat
  for +one: List<&2, S.Pool>
  for +two: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +books: H.Books
  for +moved: {[S.in_use(two), up(opened, S.unused(two))] == [up(opened, S.in_use(one)), S.unused(one)] : List<&2, Nat>}
  for +before: {said(books) == real(pool, one, large) : List<&2, Nat>}
  {said(S.open_if(opened, pool, books)) == real(pool, two, large) : List<&2, Nat>}

def a_use_is_counted(opened, pool, one, two, large, books, moved, before):
  match opened:
    case True{}:
      an_open_is_counted(pool, S.sum(large), S.in_use(one), S.unused(one), S.in_use(two), S.unused(two), books, before, moved)
    case False{}: other_pools_in_the_same_state(pool, one, two, large, books, moved, before)

law either_is_counted:
  for +placed: S.Placed
  for +pool: Nat
  for +pools: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +books: H.Books
  for +left: Nat
  for +joined: Nat
  for +onward: S.Answer
  for +moved: {after_use(placed) == before_use(placed, pools) : List<&2, Nat>}
  for +before: {said(books) == real(pool, pools, large) : List<&2, Nat>}
  for +later: balanced(pool, S.after(onward))
  balanced(pool, S.after(S.or_else(placed, pool, large, books, left, joined, onward)))

def either_is_counted(placed, pool, pools, large, books, left, joined, onward, moved, before, later):
  match placed:
    case S.Nowhere{}: later
    case S.Into{+changed, +opened}: a_use_is_counted(opened, pool, pools, changed, large, books, moved, before)

law a_new_pool_is_counted:
  for +room: Bool
  for +pool: Nat
  for +bytes: Nat
  for +most: Nat
  for +high: Nat
  for +told: {room == True{} : Bool}
  {said(H.grow_if(room, pool, bytes, most, high)) == [Nat.add(bytes, pool), 0n] : List<&2, Nat>}

def a_new_pool_is_counted(room, pool, bytes, most, high, told):
  match room:
    case True{}: {==}
    case False{}:
      Equal.cong(Bool, List<&2, Nat>, x => said(H.grow_if(x, pool, bytes, most, high)), False{}, True{}, told)

law growing_is_counted:
  for +pool: Nat
  for +new: List<&2, L.Block>
  for +pools: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +books: H.Books
  for +none: {H.empties(books) == 0n : Nat}
  for +room: {S.has_room(pool, books) == True{} : Bool}
  for +before: {said(books) == real(pool, pools, large) : List<&2, Nat>}
  {said(H.grow(pool, books)) == real(pool, S.Pool{1n, new} <> pools, large) : List<&2, Nat>}

def growing_is_counted(pool, new, pools, large, books, none, room, before):
  match books:
    case H.Books{+bytes, 1n+ +count, +most, +high}:
      +clash = Equal.sym(Nat, 1n+count, 0n, none)
      +grown = H.open(pool, H.Books{bytes, 1n+count, most, high})
      +busy = bytes_of(pool, 1n+S.in_use(pools), S.sum(large))
      one_pair(H.used(grown), H.empties(grown), busy, S.unused(pools), not_none(H.used(grown), busy, count, clash),
        not_none(H.empties(grown), S.unused(pools), count, clash))
    case H.Books{+bytes, 0n, +most, +high}:
      +busy = S.in_use(pools)
      +rest = S.sum(large)
      Equal.trans(List<&2, Nat>, said(H.grow_if(Nat.is_le(pool, Nat.sub(most, bytes)), pool, bytes, most, high)),
        [Nat.add(bytes, pool), 0n], [bytes_of(pool, 1n+busy, rest), S.unused(pools)],
        a_new_pool_is_counted(Nat.is_le(pool, Nat.sub(most, bytes)), pool, bytes, most, high,
          Equal.trans(Bool, Nat.is_le(pool, Nat.sub(most, bytes)), Nat.is_le(pool, Nat.sub(most, Nat.add(bytes, 0n))),
            True{},
            Equal.cong(Nat, Bool, x => Nat.is_le(pool, Nat.sub(most, x)), bytes, Nat.add(bytes, 0n),
              Equal.sym(Nat, Nat.add(bytes, 0n), bytes, O.nothing_more(bytes))), room)),
        one_pair(Nat.add(bytes, pool), 0n, bytes_of(pool, 1n+busy, rest), S.unused(pools),
          one_more_pool_counted(pool, bytes, busy, 1n+busy, rest,
            one_of_a_pair(bytes, 0n, bytes_of(pool, busy, rest), S.unused(pools), before), {==}),
          two_of_a_pair(bytes, 0n, bytes_of(pool, busy, rest), S.unused(pools), before)))

law either_pool_is_counted:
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
  for +told: {H.empties(books) == count : Nat}
  for +room: {S.has_room(pool, books) == fits : Bool}
  for +before: {said(books) == real(pool, pools, large) : List<&2, Nat>}
  for +later: balanced(pool, S.after(onward))
  balanced(pool, S.after(S.grow_or(count, fits, pool, new, pools, large, books, left, joined, onward)))

def either_pool_is_counted(count, fits, pool, new, pools, large, books, left, joined, onward, told, room, before, later):
  match count fits:
    case 1n+ +n _:
      a_use_is_counted(True{}, pool, pools, S.reuse(new, pools), large, books,
        an_empty_pool_used_again(new, n, pools,
          Equal.trans(Nat, 1n+n, H.empties(books), S.unused(pools), Equal.sym(Nat, H.empties(books), 1n+n, told),
            two_of_a_pair(H.used(books), H.empties(books), bytes_of(pool, S.in_use(pools), S.sum(large)),
              S.unused(pools), before))), before)
    case 0n True{}: growing_is_counted(pool, new, pools, large, books, told, room, before)
    case 0n False{}: later

# A heap that gives back empty pools counts the ones it still has.
def loose(+pool: Nat, +pools: List<&2, S.Pool>, +large: List<&2, Nat>, +books: H.Books) -> Bool:
  Bool.and(Nat.is_eq(H.used(books), bytes_of(pool, S.in_use(pools), S.sum(large))),
    Nat.is_le(H.empties(books), S.unused(pools)))

law keeping_some:
  for +pools: List<&2, S.Pool>
  for +count: Nat
  for +enough: P.le(count, S.unused(pools))
  {counts(S.keep_empty(pools, count)) == [S.in_use(pools), count] : List<&2, Nat>}

def keeping_some(pools, count, enough):
  match pools count:
    case Nil{} 0n: {==}
    case Nil{} 1n+ +n:
      Equal.cong(Bool, List<&2, Nat>, x => [0n, H.pick(x, 0n, 1n+n)], True{}, False{}, Equal.sym(Bool, False{}, True{}, enough))
    case S.Pool{0n, _} <> +rest 0n: keeping_some(rest, 0n, O.least(S.unused(rest)))
    case S.Pool{0n, _} <> +rest 1n+ +n:
      Equal.cong(List<&2, Nat>, List<&2, Nat>, x => second_up(x), counts(S.keep_empty(rest, n)), [S.in_use(rest), n],
        keeping_some(rest, n, enough))
    case S.Pool{1n+_, _} <> +rest +n:
      Equal.cong(List<&2, Nat>, List<&2, Nat>, x => first_up(x), counts(S.keep_empty(rest, n)), [S.in_use(rest), n],
        keeping_some(rest, n, enough))

law giving_back_is_counted:
  for +pool: Nat
  for +pools: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +books: H.Books
  for +left: Nat
  for +bytes: {H.used(books) == bytes_of(pool, S.in_use(pools), S.sum(large)) : Nat}
  for +enough: P.le(H.empties(books), S.unused(pools))
  balanced(pool, S.give_back(pools, large, books, left))

def giving_back_is_counted(pool, pools, large, books, left, bytes, enough):
  +count = H.empties(books)
  +kept = S.keep_empty(pools, count)
  +rest = S.sum(large)
  Equal.trans(List<&2, Nat>, said(books), [bytes_of(pool, S.in_use(pools), rest), count], real(pool, kept, large),
    one_pair(H.used(books), count, bytes_of(pool, S.in_use(pools), rest), count, bytes, {==}),
    Equal.cong(List<&2, Nat>, List<&2, Nat>, x => [bytes_of(pool, first(x), rest), second(x)], [S.in_use(pools), count],
      counts(kept), Equal.sym(List<&2, Nat>, counts(kept), [S.in_use(pools), count], keeping_some(pools, count, enough))))

law either_is_fewer:
  for +first: Bool
  for +one: Nat
  for +two: Nat
  for +limit: Nat
  for +here: P.le(one, limit)
  for +there: P.le(two, limit)
  P.le(H.pick(first, one, two), limit)

def either_is_fewer(first, one, two, limit, here, there):
  match first:
    case True{}: here
    case False{}: there

law a_heap_sheds_what_it_has:
  for +pool: Nat
  for +keep: Nat
  for +count: Nat
  for +bytes: Nat
  for +most: Nat
  for +high: Nat
  P.le(H.shed(pool, keep, count, bytes, most, high), count)

def a_heap_sheds_what_it_has(pool, keep, count, bytes, most, high):
  match count:
    case 0n: {==}
    case 1n+ +n:
      +left = H.shed(pool, keep, n, bytes, most, high)
      either_is_fewer(H.may_hold(H.with(pool, bytes, 1n+n), most, high, keep), 1n+n, left, 1n+n, O.same(1n+n),
        O.onward(left, n, 1n+n, a_heap_sheds_what_it_has(pool, keep, n, bytes, most, high), O.one_more(n)))

law a_heap_makes_room_from_what_it_has:
  for +pool: Nat
  for +count: Nat
  for +bytes: Nat
  for +most: Nat
  for +more: Nat
  P.le(H.room_for(pool, count, bytes, most, more), count)

def a_heap_makes_room_from_what_it_has(pool, count, bytes, most, more):
  match count:
    case 0n: {==}
    case 1n+ +n:
      +left = H.room_for(pool, n, bytes, most, more)
      either_is_fewer(Nat.is_le(more, Nat.sub(most, H.with(pool, bytes, 1n+n))), 1n+n, left, 1n+n, O.same(1n+n),
        O.onward(left, n, 1n+n, a_heap_makes_room_from_what_it_has(pool, n, bytes, most, more), O.one_more(n)))

law as_many:
  for +count: Nat
  for +one: Nat
  for +two: Nat
  for +fewer: P.le(count, one)
  for +same: {one == two : Nat}
  P.le(count, two)

def as_many(count, one, two, fewer, same):
  %same : P.le(count, _)
  fewer

# A free counts for one block, and moves a pool when it was the last in use.
def after_free(outcome: S.Outcome) -> List<&2, Nat>:
  match outcome:
    case S.Halted{}: Nil{}
    case S.Passed{+pools, +emptied}: [up(emptied, S.in_use(pools)), S.unused(pools)]

def before_free(outcome: S.Outcome, +pools: List<&2, S.Pool>) -> List<&2, Nat>:
  match outcome:
    case S.Halted{}: Nil{}
    case S.Passed{_, +emptied}: [S.in_use(pools), up(emptied, S.unused(pools))]

law a_free_in_this_pool:
  for +live: Nat
  for +checked: L.Checked
  for +blocks: List<&2, L.Block>
  for +rest: List<&2, S.Pool>
  {after_free(S.freed_in(live, checked, rest)) ==
    before_free(S.freed_in(live, checked, rest), S.Pool{live, blocks} <> rest) : List<&2, Nat>}

def a_free_in_this_pool(live, checked, blocks, rest):
  match live checked:
    case 0n _: {==}
    case 1n+_ L.Stopped{}: {==}
    case 1n+0n L.Freed{_}: {==}
    case 1n+1n+_ L.Freed{_}: {==}

law a_free_in_a_later_pool:
  for +live: Nat
  for +blocks: List<&2, L.Block>
  for +outcome: S.Outcome
  for +rest: List<&2, S.Pool>
  for +later: {after_free(outcome) == before_free(outcome, rest) : List<&2, Nat>}
  {after_free(S.past(S.Pool{live, blocks}, outcome)) ==
    before_free(S.past(S.Pool{live, blocks}, outcome), S.Pool{live, blocks} <> rest) : List<&2, Nat>}

def a_free_in_a_later_pool(live, blocks, outcome, rest, later):
  match outcome:
    case S.Halted{}: {==}
    case S.Passed{+changed, +emptied}:
      Equal.sym(List<&2, Nat>, [S.in_use(S.Pool{live, blocks} <> rest), up(emptied, S.unused(S.Pool{live, blocks} <> rest))],
        [up(emptied, S.in_use(S.Pool{live, blocks} <> changed)), S.unused(S.Pool{live, blocks} <> changed)],
        a_use_in_a_later_pool(live, blocks, rest, emptied, changed,
          Equal.sym(List<&2, Nat>, [up(emptied, S.in_use(changed)), S.unused(changed)],
            [S.in_use(rest), up(emptied, S.unused(rest))], later)))

law a_free_moves_one_pool:
  for +header: Nat
  for +pools: List<&2, S.Pool>
  for +at: Nat
  for +place: Nat
  for +keeps: Bool
  {after_free(S.free_in(header, pools, at, place, keeps)) ==
    before_free(S.free_in(header, pools, at, place, keeps), pools) : List<&2, Nat>}

def a_free_moves_one_pool(header, pools, at, place, keeps):
  match pools at:
    case Nil{} _: {==}
    case S.Pool{+live, +blocks} <> +rest 0n:
      a_free_in_this_pool(live, L.free_at(header, blocks, Nil{}, place, keeps), blocks, rest)
    case S.Pool{+live, +blocks} <> +rest 1n+ +n:
      a_free_in_a_later_pool(live, blocks, S.free_in(header, rest, n, place, keeps), rest,
        a_free_moves_one_pool(header, rest, n, place, keeps))

law an_emptied_pool_is_shed_or_kept:
  for +under: Bool
  for +pool: Nat
  for +keep: Nat
  for +bytes: Nat
  for +count: Nat
  for +most: Nat
  for +high: Nat
  for +now: Nat
  for +none: Nat
  for +same: {bytes == now : Nat}
  for +enough: P.le(count, none)
  {Bool.and(Nat.is_eq(H.used(H.shed_unless(under, pool, keep, bytes, count, most, high)), now),
    Nat.is_le(H.empties(H.shed_unless(under, pool, keep, bytes, count, most, high)), none)) == True{} : Bool}

law equal_numbers:
  for +a: Nat
  {Nat.is_eq(a, a) == True{} : Bool}

def equal_numbers(a):
  match a:
    case 0n: {==}
    case 1n+ +n: equal_numbers(n)

law equal_is_the_same:
  for +a: Nat
  for +b: Nat
  for +equal: {Nat.is_eq(a, b) == True{} : Bool}
  {a == b : Nat}

def equal_is_the_same(a, b, equal):
  match a b:
    case 0n 0n: {==}
    case 0n 1n+ +n: Equal.cong(Bool, Nat, x => H.pick(x, 1n+n, 0n), False{}, True{}, equal)
    case 1n+ +n 0n: Equal.cong(Bool, Nat, x => H.pick(x, 0n, 1n+n), False{}, True{}, equal)
    case 1n+ +n 1n+ +m: Equal.cong(Nat, Nat, x => 1n+x, n, m, equal_is_the_same(n, m, equal))

law the_same_is_equal:
  for +a: Nat
  for +b: Nat
  for +same: {a == b : Nat}
  {Nat.is_eq(a, b) == True{} : Bool}

def the_same_is_equal(a, b, same):
  %same : {Nat.is_eq(a, _) == True{} : Bool}
  equal_numbers(a)

def an_emptied_pool_is_shed_or_kept(under, pool, keep, bytes, count, most, high, now, none, same, enough):
  match under:
    case True{}: P.both(Nat.is_eq(bytes, now), Nat.is_le(count, none), the_same_is_equal(bytes, now, same), enough)
    case False{}:
      +left = H.shed(pool, keep, count, bytes, most, high)
      P.both(Nat.is_eq(bytes, now), Nat.is_le(left, none), the_same_is_equal(bytes, now, same),
        O.onward(left, count, none, a_heap_sheds_what_it_has(pool, keep, count, bytes, most, high), enough))

law an_emptied_pool_was_in_use:
  for +held: Bool
  for +pool: Nat
  for +keep: Nat
  for +bytes: Nat
  for +count: Nat
  for +most: Nat
  for +high: Nat
  for +now: Nat
  for +none: Nat
  for +told: {held == True{} : Bool}
  for +same: {Nat.sub(bytes, pool) == now : Nat}
  for +enough: P.le(1n+count, none)
  {Bool.and(Nat.is_eq(H.used(H.empty_if(held, pool, keep, bytes, count, most, high)), now),
    Nat.is_le(H.empties(H.empty_if(held, pool, keep, bytes, count, most, high)), none)) == True{} : Bool}

def an_emptied_pool_was_in_use(held, pool, keep, bytes, count, most, high, now, none, told, same, enough):
  match held:
    case False{}:
      O.not_both(Bool.and(Nat.is_eq(bytes, now), Nat.is_le(count, none)), True{}, told)
    case True{}:
      an_emptied_pool_is_shed_or_kept(Nat.is_le(H.with(pool, Nat.sub(bytes, pool), 1n+count), most), pool, keep,
        Nat.sub(bytes, pool), 1n+count, most, high, now, none, same, enough)

law an_emptied_pool_is_counted:
  for +pool: Nat
  for +keep: Nat
  for +books: H.Books
  for +rest: Nat
  for +busy: Nat
  for +none: Nat
  for +busy_now: Nat
  for +none_now: Nat
  for +before: {said(books) == [bytes_of(pool, busy, rest), none] : List<&2, Nat>}
  for +moved: {[1n+busy_now, none_now] == [busy, 1n+none] : List<&2, Nat>}
  {Bool.and(Nat.is_eq(H.used(H.empty(pool, keep, books)), bytes_of(pool, busy_now, rest)),
    Nat.is_le(H.empties(H.empty(pool, keep, books)), none_now)) == True{} : Bool}

def an_emptied_pool_is_counted(pool, keep, books, rest, busy, none, busy_now, none_now, before, moved):
  match books:
    case H.Books{+bytes, +count, +most, +high}:
      +now = bytes_of(pool, busy_now, rest)
      +was = Equal.trans(Nat, bytes, bytes_of(pool, busy, rest), Nat.add(pool, now),
        one_of_a_pair(bytes, count, bytes_of(pool, busy, rest), none, before),
        Equal.trans(Nat, bytes_of(pool, busy, rest), bytes_of(pool, 1n+busy_now, rest), Nat.add(pool, now),
          Equal.cong(Nat, Nat, x => bytes_of(pool, x, rest), busy, 1n+busy_now,
            Equal.sym(Nat, 1n+busy_now, busy, one_of_a_pair(1n+busy_now, none_now, busy, 1n+none, moved))),
          O.sum_associates(pool, Nat.mul(busy_now, pool), rest)))
      an_emptied_pool_was_in_use(Nat.is_le(pool, bytes), pool, keep, bytes, count, most, high, now, none_now,
        as_many(pool, Nat.add(pool, now), bytes, O.more_is_more(pool, now), Equal.sym(Nat, bytes, Nat.add(pool, now), was)),
        Equal.trans(Nat, Nat.sub(bytes, pool), Nat.sub(Nat.add(pool, now), pool), now,
          Equal.cong(Nat, Nat, x => Nat.sub(x, pool), bytes, Nat.add(pool, now), was),
          O.taking_back_what_was_added(pool, now)),
        as_many(1n+count, 1n+count, none_now, O.same(1n+count),
          Equal.trans(Nat, 1n+count, 1n+none, none_now,
            Equal.cong(Nat, Nat, x => 1n+x, count, none, two_of_a_pair(bytes, count, bytes_of(pool, busy, rest), none, before)),
            Equal.sym(Nat, none_now, 1n+none, two_of_a_pair(1n+busy_now, none_now, busy, 1n+none, moved)))))

law a_free_leaves_the_books_loose:
  for +emptied: Bool
  for +pool: Nat
  for +keep: Nat
  for +one: List<&2, S.Pool>
  for +two: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +books: H.Books
  for +moved: {[up(emptied, S.in_use(two)), S.unused(two)] == [S.in_use(one), up(emptied, S.unused(one))] : List<&2, Nat>}
  for +before: {said(books) == real(pool, one, large) : List<&2, Nat>}
  {loose(pool, two, large, S.empty_if(emptied, pool, keep, books)) == True{} : Bool}

law even_books_are_loose:
  for +pool: Nat
  for +pools: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +books: H.Books
  for +before: {said(books) == real(pool, pools, large) : List<&2, Nat>}
  {loose(pool, pools, large, books) == True{} : Bool}

def even_books_are_loose(pool, pools, large, books, before):
  +bytes = bytes_of(pool, S.in_use(pools), S.sum(large))
  P.both(Nat.is_eq(H.used(books), bytes), Nat.is_le(H.empties(books), S.unused(pools)),
    the_same_is_equal(H.used(books), bytes, one_of_a_pair(H.used(books), H.empties(books), bytes, S.unused(pools), before)),
    as_many(H.empties(books), H.empties(books), S.unused(pools), O.same(H.empties(books)),
      two_of_a_pair(H.used(books), H.empties(books), bytes, S.unused(pools), before)))

def a_free_leaves_the_books_loose(emptied, pool, keep, one, two, large, books, moved, before):
  match emptied:
    case True{}:
      an_emptied_pool_is_counted(pool, keep, books, S.sum(large), S.in_use(one), S.unused(one), S.in_use(two), S.unused(two),
        before, moved)
    case False{}:
      even_books_are_loose(pool, two, large, books, other_pools_in_the_same_state(pool, one, two, large, books, moved, before))

law a_heap_gives_back_from_loose_books:
  for +pool: Nat
  for +pools: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +books: H.Books
  for +left: Nat
  for +before: {loose(pool, pools, large, books) == True{} : Bool}
  balanced(pool, S.give_back(pools, large, books, left))

def a_heap_gives_back_from_loose_books(pool, pools, large, books, left, before):
  +bytes = bytes_of(pool, S.in_use(pools), S.sum(large))
  +equal = Nat.is_eq(H.used(books), bytes)
  +fewer = Nat.is_le(H.empties(books), S.unused(pools))
  giving_back_is_counted(pool, pools, large, books, left,
    equal_is_the_same(H.used(books), bytes, O.first_of_both(equal, fewer, before)), O.second_of_both(equal, fewer, before))

law shedding_leaves_the_books_loose:
  for +pool: Nat
  for +keep: Nat
  for +pools: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +bytes: Nat
  for +count: Nat
  for +most: Nat
  for +high: Nat
  for +before: {Bool.and(Nat.is_eq(bytes, bytes_of(pool, S.in_use(pools), S.sum(large))),
    Nat.is_le(count, S.unused(pools))) == True{} : Bool}
  {loose(pool, pools, large, H.shed_books(pool, keep, bytes, count, most, high)) == True{} : Bool}

def shedding_leaves_the_books_loose(pool, keep, pools, large, bytes, count, most, high, before):
  +equal = Nat.is_eq(bytes, bytes_of(pool, S.in_use(pools), S.sum(large)))
  +left = H.shed(pool, keep, count, bytes, most, high)
  P.both(equal, Nat.is_le(left, S.unused(pools)), O.first_of_both(equal, Nat.is_le(count, S.unused(pools)), before),
    O.onward(left, count, S.unused(pools), a_heap_sheds_what_it_has(pool, keep, count, bytes, most, high),
      O.second_of_both(equal, Nat.is_le(count, S.unused(pools)), before)))

law a_counted_free_leaves_the_books_loose:
  for +left: Nat
  for +pool: Nat
  for +keep: Nat
  for +often: Nat
  for +pools: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +books: H.Books
  for +before: {loose(pool, pools, large, books) == True{} : Bool}
  balanced(pool, S.with_ledger(pools, large, H.count_free(pool, keep, often, books, left)))

def a_counted_free_leaves_the_books_loose(left, pool, keep, often, pools, large, books, before):
  match left books:
    case 1n+ +n +books: a_heap_gives_back_from_loose_books(pool, pools, large, books, n, before)
    case 0n H.Books{+bytes, +count, +most, +high}:
      a_heap_gives_back_from_loose_books(pool, pools, large, H.lower(pool, keep, H.Books{bytes, count, most, high}), often,
        shedding_leaves_the_books_loose(pool, keep, pools, large, bytes, count, most,
          Nat.max(Nat.sub(high, pool), bytes), before))

law a_free_is_counted:
  for +outcome: S.Outcome
  for +pool: Nat
  for +keep: Nat
  for +often: Nat
  for +pools: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +books: H.Books
  for +left: Nat
  for +moved: {after_free(outcome) == before_free(outcome, pools) : List<&2, Nat>}
  for +before: {said(books) == real(pool, pools, large) : List<&2, Nat>}
  balanced(pool, S.finish_free(outcome, pool, keep, often, pools, large, books, left))

def a_free_is_counted(outcome, pool, keep, often, pools, large, books, left, moved, before):
  match outcome:
    case S.Halted{}: before
    case S.Passed{+changed, +emptied}:
      a_counted_free_leaves_the_books_loose(left, pool, keep, often, changed, large, S.empty_if(emptied, pool, keep, books),
        a_free_leaves_the_books_loose(emptied, pool, keep, pools, changed, large, books, moved, before))

# A large block adds its bytes, and takes them away again.
law more_large_bytes:
  for +pool: Nat
  for +bytes: Nat
  for +busy: Nat
  for +rest: Nat
  for +len: Nat
  for +was: {bytes == bytes_of(pool, busy, rest) : Nat}
  {Nat.add(bytes, len) == bytes_of(pool, busy, Nat.add(len, rest)) : Nat}

def more_large_bytes(pool, bytes, busy, rest, len, was):
  +all = Nat.mul(busy, pool)
  Equal.trans(Nat, Nat.add(bytes, len), Nat.add(Nat.add(all, rest), len), Nat.add(all, Nat.add(len, rest)),
    Equal.cong(Nat, Nat, x => Nat.add(x, len), bytes, Nat.add(all, rest), was),
    Equal.trans(Nat, Nat.add(Nat.add(all, rest), len), Nat.add(all, Nat.add(rest, len)), Nat.add(all, Nat.add(len, rest)),
      O.sum_associates(all, rest, len),
      Equal.cong(Nat, Nat, x => Nat.add(all, x), Nat.add(rest, len), Nat.add(len, rest), O.sum_commutes(rest, len))))

law a_large_block_is_counted:
  for +fits: Bool
  for +pool: Nat
  for +keep: Nat
  for +len: Nat
  for +pools: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +bytes: Nat
  for +count: Nat
  for +most: Nat
  for +high: Nat
  for +left: Nat
  for +was: {bytes == bytes_of(pool, S.in_use(pools), S.sum(large)) : Nat}
  for +enough: P.le(count, S.unused(pools))
  balanced(pool, S.after(S.add_large(fits, len, pools, large, H.rise_if(fits, pool, keep, len, bytes, count, most, high),
    left)))

def a_large_block_is_counted(fits, pool, keep, len, pools, large, bytes, count, most, high, left, was, enough):
  match fits:
    case False{}: giving_back_is_counted(pool, pools, large, H.Books{bytes, count, most, high}, left, was, enough)
    case True{}:
      +now = Nat.add(bytes, len)
      +peak = Nat.max(high, now)
      +after = H.shed(pool, keep, count, now, most, peak)
      giving_back_is_counted(pool, pools, len <> large, H.shed_books(pool, keep, now, count, most, peak), left,
        more_large_bytes(pool, bytes, S.in_use(pools), S.sum(large), len, was),
        O.onward(after, count, S.unused(pools), a_heap_sheds_what_it_has(pool, keep, count, now, most, peak), enough))

law a_large_block_or_none_is_counted:
  for +fits: Bool
  for +pool: Nat
  for +len: Nat
  for +pools: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +risen: H.Books
  for +books: H.Books
  for +left: Nat
  for +one: balanced(pool, S.after(S.add_large(fits, len, pools, large, risen, left)))
  for +two: balanced(pool, S.after(S.add_large(False{}, len, pools, large, books, left)))
  balanced(pool, S.after(S.add_large(fits, len, pools, large, H.unless_refused(fits, risen, books), left)))

def a_large_block_or_none_is_counted(fits, pool, len, pools, large, risen, books, left, one, two):
  match fits:
    case True{}: one
    case False{}: two

law one_large_block_and_the_rest:
  for +large: List<&2, Nat>
  for +at: Nat
  {S.sum(large) == Nat.add(S.size_at(large, at), S.sum(S.without(large, at))) : Nat}

def one_large_block_and_the_rest(large, at):
  match large at:
    case Nil{} _: {==}
    case _ <> _ 0n: {==}
    case +len <> +rest 1n+ +n:
      +size = S.size_at(rest, n)
      +left = S.sum(S.without(rest, n))
      Equal.trans(Nat, Nat.add(len, S.sum(rest)), Nat.add(len, Nat.add(size, left)), Nat.add(size, Nat.add(len, left)),
        Equal.cong(Nat, Nat, x => Nat.add(len, x), S.sum(rest), Nat.add(size, left), one_large_block_and_the_rest(rest, n)),
        O.sum_swaps(len, size, left))

law fewer_large_bytes:
  for +pool: Nat
  for +bytes: Nat
  for +busy: Nat
  for +rest: Nat
  for +size: Nat
  for +left: Nat
  for +was: {bytes == bytes_of(pool, busy, rest) : Nat}
  for +parts: {rest == Nat.add(size, left) : Nat}
  {Nat.sub(bytes, size) == bytes_of(pool, busy, left) : Nat}

def fewer_large_bytes(pool, bytes, busy, rest, size, left, was, parts):
  +all = Nat.mul(busy, pool)
  +sum = Nat.add(size, Nat.add(all, left))
  Equal.trans(Nat, Nat.sub(bytes, size), Nat.sub(sum, size), Nat.add(all, left),
    Equal.cong(Nat, Nat, x => Nat.sub(x, size), bytes, sum,
      Equal.trans(Nat, bytes, Nat.add(all, rest), sum, was,
        Equal.trans(Nat, Nat.add(all, rest), Nat.add(all, Nat.add(size, left)), sum,
          Equal.cong(Nat, Nat, x => Nat.add(all, x), rest, Nat.add(size, left), parts), O.sum_swaps(all, size, left)))),
    O.taking_back_what_was_added(size, Nat.add(all, left)))

law a_step_is_counted:
  for +header: Nat
  for +room: Nat
  for +most: Nat
  for +pool: Nat
  for +keep: Nat
  for +often: Nat
  for +change: S.Step
  for +heap: S.Heap
  for +before: balanced(pool, heap)
  balanced(pool, S.after(S.take_step(header, room, most, pool, keep, often, change, heap)))

def a_step_is_counted(header, room, most, pool, keep, often, change, heap, before):
  match change heap:
    case S.Small{+size, +reach, +exact, +picks} S.Heap{+pools, +large, +books, +left}:
      +want : S.Want = S.AtLeast{reach, size}
      +first = S.first_of(most, picks)
      +count = S.how_many(first)
      +some = S.join_picks(header, first, pools)
      +every = S.join_all(header, some)
      +new = L.cut(header, Nil{}, size, room, Nil{})
      +last = S.last_try(header, pool, want, some, large, books, left)
      +third = S.join_first(header, pool, want, new, some, count, large, books, left)
      +now = other_pools_in_the_same_state(pool, pools, some, large, books, joins_move_no_pool(header, first, pools), before)
      +end = other_pools_in_the_same_state(pool, some, every, large, books, joining_all_moves_no_pool(header, some), now)
      either_is_counted(S.try_if(exact, S.try_pools(header, S.Exact{size}, pools)), pool, pools, large, books, left, 0n,
        S.or_else(S.try_pools(header, want, pools), pool, large, books, left, 0n, third),
        a_try_if_moves_one_pool(exact, S.try_pools(header, S.Exact{size}, pools), pools,
          a_try_moves_one_pool(header, S.Exact{size}, pools)), before,
        either_is_counted(S.try_pools(header, want, pools), pool, pools, large, books, left, 0n, third,
          a_try_moves_one_pool(header, want, pools), before,
          either_is_counted(S.try_pools(header, want, some), pool, some, large, books, left, count,
            S.grow_or(H.empties(books), S.has_room(pool, books), pool, new, some, large, books, left, count, last),
            a_try_moves_one_pool(header, want, some), now,
            either_pool_is_counted(H.empties(books), S.has_room(pool, books), pool, new, some, large, books, left, count,
              last, {==}, {==}, now,
              either_is_counted(S.try_pools(header, want, every), pool, every, large, books, left, S.kept_in(some),
                S.Refused{S.Heap{every, large, books, left}}, a_try_moves_one_pool(header, want, every), end, end)))))
    case S.Large{+len} S.Heap{+pools, +large, H.Books{+bytes, +count, +top, +high}, +left}:
      +fewer = H.room_for(pool, count, bytes, top, len)
      +all = bytes_of(pool, S.in_use(pools), S.sum(large))
      +fits = Nat.is_le(len, Nat.sub(top, H.with(pool, bytes, fewer)))
      a_large_block_or_none_is_counted(fits, pool, len, pools, large,
        H.rise_if(fits, pool, keep, len, bytes, fewer, top, high), H.Books{bytes, count, top, high}, left,
        a_large_block_is_counted(fits, pool, keep, len, pools, large, bytes, fewer, top, high, left,
          one_of_a_pair(bytes, count, all, S.unused(pools), before),
          as_many(fewer, count, S.unused(pools), a_heap_makes_room_from_what_it_has(pool, count, bytes, top, len),
            two_of_a_pair(bytes, count, all, S.unused(pools), before))),
        a_large_block_is_counted(False{}, pool, keep, len, pools, large, bytes, count, top, high, left,
          one_of_a_pair(bytes, count, all, S.unused(pools), before),
          as_many(count, count, S.unused(pools), O.same(count),
            two_of_a_pair(bytes, count, all, S.unused(pools), before))))
    case S.FreeSmall{+at, +place, +keeps} S.Heap{+pools, +large, +books, +left}:
      a_free_is_counted(S.free_in(header, pools, at, place, keeps), pool, keep, often, pools, large, books, left,
        a_free_moves_one_pool(header, pools, at, place, keeps), before)
    case S.FreeLarge{+at} S.Heap{+pools, +large, H.Books{+bytes, +count, _, _}, _}:
      +size = S.size_at(large, at)
      +rest = S.sum(S.without(large, at))
      +busy = S.in_use(pools)
      +all = bytes_of(pool, busy, S.sum(large))
      one_pair(Nat.sub(bytes, size), count, bytes_of(pool, busy, rest), S.unused(pools),
        fewer_large_bytes(pool, bytes, busy, S.sum(large), size, rest, one_of_a_pair(bytes, count, all, S.unused(pools), before),
          one_large_block_and_the_rest(large, at)), two_of_a_pair(bytes, count, all, S.unused(pools), before))
    case S.Resize{+at, +place, +size} S.Heap{+pools, +large, +books, +left}:
      +fits = S.resizes_in(header, pools, at, place, size)
      +then : S.Heap = S.Heap{S.resize_in(header, pools, at, place, size), large, books, left}
      %Equal.sym(S.Heap, S.after(S.served_if(fits, then)), then, Resize.either_answer_leaves_the_heap(fits, then)) : balanced(pool, _)
      other_pools_in_the_same_state(pool, pools, S.resize_in(header, pools, at, place, size), large, books,
        a_resize_moves_no_pool(header, pools, at, place, size), before)
    case S.Settle{} S.Heap{+pools, +large, H.Books{+bytes, +count, +top, +high}, +left}:
      a_heap_gives_back_from_loose_books(pool, pools, large, H.shed_books(pool, keep, bytes, count, top, bytes), left,
        shedding_leaves_the_books_loose(pool, keep, pools, large, bytes, count, top, bytes,
          even_books_are_loose(pool, pools, large, H.Books{bytes, count, top, high}, before)))
    case S.Trim{} S.Heap{+pools, +large, H.Books{+bytes, +count, +top, _}, +left}:
      giving_back_is_counted(pool, pools, large, H.Books{bytes, 0n, top, bytes}, left,
        one_of_a_pair(bytes, count, bytes_of(pool, S.in_use(pools), S.sum(large)), S.unused(pools), before),
        O.least(S.unused(pools)))
    case S.Cap{+limit} S.Heap{+pools, +large, H.Books{+bytes, +count, +top, +high}, +left}:
      a_heap_gives_back_from_loose_books(pool, pools, large, H.shed_books(pool, keep, bytes, count, limit, high), left,
        shedding_leaves_the_books_loose(pool, keep, pools, large, bytes, count, limit, high,
          even_books_are_loose(pool, pools, large, H.Books{bytes, count, top, high}, before)))

law a_history_is_counted:
  for +header: Nat
  for +room: Nat
  for +most: Nat
  for +pool: Nat
  for +keep: Nat
  for +often: Nat
  for +steps: List<&2, S.Step>
  for +heap: S.Heap
  for +before: balanced(pool, heap)
  balanced(pool, S.run(S.Shape{header, room, most, H.Shape{pool, keep, often}}, steps, heap))

def a_history_is_counted(header, room, most, pool, keep, often, steps, heap, before):
  match steps:
    case Nil{}: before
    case +change <> +rest:
      a_history_is_counted(header, room, most, pool, keep, often, rest,
        S.after(S.take_step(header, room, most, pool, keep, often, change, heap)),
        a_step_is_counted(header, room, most, pool, keep, often, change, heap, before))

law balanced_books_count_the_bytes:
  for +pool: Nat
  for +heap: S.Heap
  for +before: balanced(pool, heap)
  {H.used(S.books_of(heap)) == Nat.add(Nat.mul(S.in_use(S.pools_of(heap)), pool), S.sum(S.large_of(heap))) : Nat}

def balanced_books_count_the_bytes(pool, heap, before):
  match heap:
    case S.Heap{+pools, +large, +books, _}:
      one_of_a_pair(H.used(books), H.empties(books), bytes_of(pool, S.in_use(pools), S.sum(large)), S.unused(pools), before)

law balanced_books_count_the_pools:
  for +pool: Nat
  for +heap: S.Heap
  for +before: balanced(pool, heap)
  {H.empties(S.books_of(heap)) == S.unused(S.pools_of(heap)) : Nat}

def balanced_books_count_the_pools(pool, heap, before):
  match heap:
    case S.Heap{+pools, +large, +books, _}:
      two_of_a_pair(H.used(books), H.empties(books), bytes_of(pool, S.in_use(pools), S.sum(large)), S.unused(pools), before)

def S.the_heap_counts_its_empty_pools(shape, top, steps):
  match shape:
    case S.Shape{+header, +room, +most, H.Shape{+pool, +keep, +often}}:
      +it : S.Shape = S.Shape{header, room, most, H.Shape{pool, keep, often}}
      balanced_books_count_the_pools(pool, S.run(it, steps, S.start(it, top)),
        a_history_is_counted(header, room, most, pool, keep, often, steps, S.start(it, top), {==}))

def S.the_heap_counts_its_bytes_in_use(shape, top, steps):
  match shape:
    case S.Shape{+header, +room, +most, H.Shape{+pool, +keep, +often}}:
      +it : S.Shape = S.Shape{header, room, most, H.Shape{pool, keep, often}}
      balanced_books_count_the_bytes(pool, S.run(it, steps, S.start(it, top)),
        a_history_is_counted(header, room, most, pool, keep, often, steps, S.start(it, top), {==}))

def S.a_heap_can_reach_each_condition(): {==}
