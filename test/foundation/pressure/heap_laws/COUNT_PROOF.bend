import Base
import ./LAWS.bend as L
import ./HOLD.bend as H
import ./SERVE.bend as S
import ./BLOCK_PROOF.bend as Block
import ./RESIZE_PROOF.bend as Resize
import ./PEAK_PROOF.bend as K
import ./ORDER.bend as O

# A pool counts its blocks in use through every step.

law blocks_in_use_add_up:
  for +before: List<&2, L.Block>
  for +after: List<&2, L.Block>
  {S.uses(L.whole(before, after)) == Nat.add(S.uses(before), S.uses(after)) : Nat}

def blocks_in_use_add_up(before, after):
  match before:
    case Nil{}: {==}
    case L.Free{+bytes} <> +rest: blocks_in_use_add_up(rest, L.Free{bytes} <> after)
    case L.Kept{+bytes} <> +rest: blocks_in_use_add_up(rest, L.Kept{bytes} <> after)
    case L.Used{+bytes} <> +rest:
      Equal.trans(Nat, S.uses(L.whole(rest, L.Used{bytes} <> after)), Nat.add(S.uses(rest), 1n+S.uses(after)),
        1n+Nat.add(S.uses(rest), S.uses(after)), blocks_in_use_add_up(rest, L.Used{bytes} <> after),
        O.add_after(S.uses(rest), S.uses(after)))

law one_more_in_use:
  for +before: List<&2, L.Block>
  for +bytes: Nat
  for +after: List<&2, L.Block>
  {S.uses(L.whole(before, L.Used{bytes} <> after)) == 1n+S.uses(L.whole(before, after)) : Nat}

def one_more_in_use(before, bytes, after):
  Equal.trans(Nat, S.uses(L.whole(before, L.Used{bytes} <> after)), 1n+Nat.add(S.uses(before), S.uses(after)),
    1n+S.uses(L.whole(before, after)),
    Equal.trans(Nat, S.uses(L.whole(before, L.Used{bytes} <> after)), Nat.add(S.uses(before), 1n+S.uses(after)),
      1n+Nat.add(S.uses(before), S.uses(after)), blocks_in_use_add_up(before, L.Used{bytes} <> after),
      O.add_after(S.uses(before), S.uses(after))),
    Equal.cong(Nat, Nat, x => 1n+x, Nat.add(S.uses(before), S.uses(after)), S.uses(L.whole(before, after)),
      Equal.sym(Nat, S.uses(L.whole(before, after)), Nat.add(S.uses(before), S.uses(after)),
        blocks_in_use_add_up(before, after))))

law a_block_not_in_use_counts_for_none:
  for +before: List<&2, L.Block>
  for +one: List<&2, L.Block>
  for +two: List<&2, L.Block>
  for +same: {S.uses(one) == S.uses(two) : Nat}
  {S.uses(L.whole(before, one)) == S.uses(L.whole(before, two)) : Nat}

def a_block_not_in_use_counts_for_none(before, one, two, same):
  Equal.trans(Nat, S.uses(L.whole(before, one)), Nat.add(S.uses(before), S.uses(one)), S.uses(L.whole(before, two)),
    blocks_in_use_add_up(before, one),
    Equal.trans(Nat, Nat.add(S.uses(before), S.uses(one)), Nat.add(S.uses(before), S.uses(two)),
      S.uses(L.whole(before, two)),
      Equal.cong(Nat, Nat, x => Nat.add(S.uses(before), x), S.uses(one), S.uses(two), same),
      Equal.sym(Nat, S.uses(L.whole(before, two)), Nat.add(S.uses(before), S.uses(two)),
        blocks_in_use_add_up(before, two))))

law a_freed_block_counts_for_none:
  for +header: Nat
  for +before: List<&2, L.Block>
  for +bytes: Nat
  for +after: List<&2, L.Block>
  {S.uses(L.release(header, before, bytes, after)) == S.uses(L.whole(before, after)) : Nat}

def a_freed_block_counts_for_none(header, before, bytes, after):
  Equal.cong(List<&2, Nat>, Nat, x => L.count(x), L.in_use(L.release(header, before, bytes, after)),
    L.in_use(L.whole(before, after)), L.freeing_a_block_changes_no_other_used_block(header, before, bytes, after))

law a_cut_block_counts_once_when:
  for +spare: L.Room
  for +header: Nat
  for +before: List<&2, L.Block>
  for +size: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  {S.uses(L.cut_to(spare, header, before, size, bytes, after)) == 1n+S.uses(L.whole(before, after)) : Nat}

def a_cut_block_counts_once_when(spare, header, before, size, bytes, after):
  match spare:
    case L.Short{}: one_more_in_use(before, bytes, after)
    case L.Left{+rest}:
      Equal.trans(Nat, S.uses(L.release(header, L.Used{size} <> before, rest, after)),
        S.uses(L.whole(before, L.Used{size} <> after)), 1n+S.uses(L.whole(before, after)),
        a_freed_block_counts_for_none(header, L.Used{size} <> before, rest, after), one_more_in_use(before, size, after))

law a_cut_block_counts_once:
  for +header: Nat
  for +before: List<&2, L.Block>
  for +size: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  {S.uses(L.cut(header, before, size, bytes, after)) == 1n+S.uses(L.whole(before, after)) : Nat}

def a_cut_block_counts_once(header, before, size, bytes, after):
  a_cut_block_counts_once_when(L.room(Nat.add(size, header), bytes), header, before, size, bytes, after)

def uses_or(tried: S.Tried, other: Nat) -> Nat:
  match tried:
    case S.Missing{}: other
    case S.Found{blocks}: S.uses(blocks)

law one_more_block_tried:
  for +yes: Bool
  for +here: List<&2, L.Block>
  for +onward: S.Tried
  for +count: Nat
  for +one: {S.uses(here) == count : Nat}
  for +two: {uses_or(onward, count) == count : Nat}
  {uses_or(S.found_or(yes, here, onward), count) == count : Nat}

def one_more_block_tried(yes, here, onward, count, one, two):
  match yes:
    case True{}: one
    case False{}: two

law a_block_found_counts_once:
  for +header: Nat
  for +want: S.Want
  for +after: List<&2, L.Block>
  for +before: List<&2, L.Block>
  {uses_or(S.try_blocks(header, want, after, before), 1n+S.uses(L.whole(before, after))) ==
    1n+S.uses(L.whole(before, after)) : Nat}

def a_block_found_counts_once(header, want, after, before):
  match want after:
    case _ Nil{}: {==}
    case S.Exact{+size} L.Used{+bytes} <> +rest:
      a_block_found_counts_once(header, S.Exact{size}, rest, L.Used{bytes} <> before)
    case S.AtLeast{+reach, +size} L.Used{+bytes} <> +rest:
      a_block_found_counts_once(header, S.AtLeast{reach, size}, rest, L.Used{bytes} <> before)
    case S.Exact{+size} L.Free{+bytes} <> +rest:
      a_block_found_counts_once(header, S.Exact{size}, rest, L.Free{bytes} <> before)
    case S.AtLeast{+reach, +size} L.Kept{+bytes} <> +rest:
      a_block_found_counts_once(header, S.AtLeast{reach, size}, rest, L.Kept{bytes} <> before)
    case S.Exact{+size} L.Kept{+bytes} <> +rest:
      one_more_block_tried(Nat.is_eq(bytes, size), L.whole(before, L.Used{bytes} <> rest),
        S.try_blocks(header, S.Exact{size}, rest, L.Kept{bytes} <> before),
        1n+S.uses(L.whole(before, L.Kept{bytes} <> rest)),
        Equal.trans(Nat, S.uses(L.whole(before, L.Used{bytes} <> rest)), 1n+S.uses(L.whole(before, rest)),
          1n+S.uses(L.whole(before, L.Kept{bytes} <> rest)), one_more_in_use(before, bytes, rest),
          Equal.cong(Nat, Nat, x => 1n+x, S.uses(L.whole(before, rest)), S.uses(L.whole(before, L.Kept{bytes} <> rest)),
            a_block_not_in_use_counts_for_none(before, rest, L.Kept{bytes} <> rest, {==}))),
        a_block_found_counts_once(header, S.Exact{size}, rest, L.Kept{bytes} <> before))
    case S.AtLeast{+reach, +size} L.Free{+bytes} <> +rest:
      one_more_block_tried(Nat.is_le(reach, bytes), L.cut(header, before, size, bytes, rest),
        S.try_blocks(header, S.AtLeast{reach, size}, rest, L.Free{bytes} <> before),
        1n+S.uses(L.whole(before, L.Free{bytes} <> rest)),
        Equal.trans(Nat, S.uses(L.cut(header, before, size, bytes, rest)), 1n+S.uses(L.whole(before, rest)),
          1n+S.uses(L.whole(before, L.Free{bytes} <> rest)), a_cut_block_counts_once(header, before, size, bytes, rest),
          Equal.cong(Nat, Nat, x => 1n+x, S.uses(L.whole(before, rest)), S.uses(L.whole(before, L.Free{bytes} <> rest)),
            a_block_not_in_use_counts_for_none(before, rest, L.Free{bytes} <> rest, {==}))),
        a_block_found_counts_once(header, S.AtLeast{reach, size}, rest, L.Free{bytes} <> before))

law both_hold:
  for +a: Bool
  for +b: Bool
  for +one: {a == True{} : Bool}
  for +two: {b == True{} : Bool}
  {Bool.and(a, b) == True{} : Bool}

def both_hold(a, b, one, two):
  match a:
    case True{}: two
    case False{}: one

# Swap the blocks of the first pool for others in the same number of uses.
law a_pool_still_tallies:
  for +live: Nat
  for +one: Nat
  for +two: Nat
  for +rest: List<&2, S.Pool>
  for +same: {two == one : Nat}
  for +before: {Bool.and(Nat.is_eq(live, one), S.tallied(rest)) == True{} : Bool}
  {Bool.and(Nat.is_eq(live, two), S.tallied(rest)) == True{} : Bool}

def a_pool_still_tallies(live, one, two, rest, same, before):
  %Equal.sym(Nat, two, one, same) : {Bool.and(Nat.is_eq(live, _), S.tallied(rest)) == True{} : Bool}
  before

def tallied_or(placed: S.Placed) -> Bool:
  match placed:
    case S.Nowhere{}: True{}
    case S.Into{pools, _}: S.tallied(pools)

law one_more_pool_tallies:
  for +here: S.Tried
  for +onward: S.Placed
  for +live: Nat
  for +blocks: List<&2, L.Block>
  for +rest: List<&2, S.Pool>
  for +once: {uses_or(here, 1n+S.uses(blocks)) == 1n+S.uses(blocks) : Nat}
  for +later: {tallied_or(onward) == True{} : Bool}
  for +before: {Bool.and(Nat.is_eq(live, S.uses(blocks)), S.tallied(rest)) == True{} : Bool}
  {tallied_or(S.placed_or(here, live, blocks, rest, onward)) == True{} : Bool}

def one_more_pool_tallies(here, onward, live, blocks, rest, once, later, before):
  match here onward:
    case S.Found{+changed} _: a_pool_still_tallies(1n+live, 1n+S.uses(blocks), S.uses(changed), rest, once, before)
    case S.Missing{} S.Nowhere{}: {==}
    case S.Missing{} S.Into{+pools, _}:
      both_hold(Nat.is_eq(live, S.uses(blocks)), S.tallied(pools),
        O.first_of_both(Nat.is_eq(live, S.uses(blocks)), S.tallied(rest), before), later)

law a_try_tallies:
  for +header: Nat
  for +want: S.Want
  for +pools: List<&2, S.Pool>
  for +before: {S.tallied(pools) == True{} : Bool}
  {tallied_or(S.try_pools(header, want, pools)) == True{} : Bool}

def a_try_tallies(header, want, pools, before):
  match pools:
    case Nil{}: {==}
    case S.Pool{+live, +blocks} <> +rest:
      one_more_pool_tallies(S.try_blocks(header, want, blocks, Nil{}), S.try_pools(header, want, rest), live, blocks, rest,
        a_block_found_counts_once(header, want, blocks, Nil{}),
        a_try_tallies(header, want, rest, O.second_of_both(Nat.is_eq(live, S.uses(blocks)), S.tallied(rest), before)),
        before)

law a_try_if_tallies:
  for +asked: Bool
  for +placed: S.Placed
  for +before: {tallied_or(placed) == True{} : Bool}
  {tallied_or(S.try_if(asked, placed)) == True{} : Bool}

def a_try_if_tallies(asked, placed, before):
  match asked:
    case True{}: before
    case False{}: {==}

law a_joined_block_counts_for_none:
  for +header: Nat
  for +after: List<&2, L.Block>
  for +before: List<&2, L.Block>
  for +place: Nat
  {S.uses(L.act_at(header, after, before, place, L.Join{})) == S.uses(L.whole(before, after)) : Nat}

def a_joined_block_counts_for_none(header, after, before, place):
  match after place:
    case Nil{} _: {==}
    case L.Free{_} <> _ 0n: {==}
    case L.Used{_} <> _ 0n: {==}
    case L.Kept{+bytes} <> +rest 0n:
      Equal.trans(Nat, S.uses(L.release(header, before, bytes, rest)), S.uses(L.whole(before, rest)),
        S.uses(L.whole(before, L.Kept{bytes} <> rest)), a_freed_block_counts_for_none(header, before, bytes, rest),
        a_block_not_in_use_counts_for_none(before, rest, L.Kept{bytes} <> rest, {==}))
    case +block <> +rest 1n+ +n: a_joined_block_counts_for_none(header, rest, block <> before, n)

law the_rest_tallies:
  for +live: Nat
  for +count: Nat
  for +rest: List<&2, S.Pool>
  for +changed: List<&2, S.Pool>
  for +later: {S.tallied(changed) == True{} : Bool}
  for +before: {Bool.and(Nat.is_eq(live, count), S.tallied(rest)) == True{} : Bool}
  {Bool.and(Nat.is_eq(live, count), S.tallied(changed)) == True{} : Bool}

def the_rest_tallies(live, count, rest, changed, later, before):
  both_hold(Nat.is_eq(live, count), S.tallied(changed),
    O.first_of_both(Nat.is_eq(live, count), S.tallied(rest), before), later)

law a_join_tallies:
  for +header: Nat
  for +pools: List<&2, S.Pool>
  for +at: Nat
  for +place: Nat
  for +before: {S.tallied(pools) == True{} : Bool}
  {S.tallied(S.join_one(header, pools, at, place)) == True{} : Bool}

def a_join_tallies(header, pools, at, place, before):
  match pools at:
    case Nil{} _: {==}
    case S.Pool{+live, +blocks} <> +rest 0n:
      a_pool_still_tallies(live, S.uses(blocks), S.uses(L.act_at(header, blocks, Nil{}, place, L.Join{})), rest,
        a_joined_block_counts_for_none(header, blocks, Nil{}, place), before)
    case S.Pool{+live, +blocks} <> +rest 1n+ +n:
      the_rest_tallies(live, S.uses(blocks), rest, S.join_one(header, rest, n, place),
        a_join_tallies(header, rest, n, place,
          O.second_of_both(Nat.is_eq(live, S.uses(blocks)), S.tallied(rest), before)), before)

law joins_tally:
  for +header: Nat
  for +picks: List<&2, S.Pick>
  for +pools: List<&2, S.Pool>
  for +before: {S.tallied(pools) == True{} : Bool}
  {S.tallied(S.join_picks(header, picks, pools)) == True{} : Bool}

def joins_tally(header, picks, pools, before):
  match picks:
    case Nil{}: before
    case S.Pick{+at, +place} <> +rest:
      joins_tally(header, rest, S.join_one(header, pools, at, place), a_join_tallies(header, pools, at, place, before))

law joining_all_tallies:
  for +header: Nat
  for +pools: List<&2, S.Pool>
  for +before: {S.tallied(pools) == True{} : Bool}
  {S.tallied(S.join_all(header, pools)) == True{} : Bool}

def joining_all_tallies(header, pools, before):
  match pools:
    case Nil{}: {==}
    case S.Pool{+live, +blocks} <> +rest:
      a_pool_still_tallies(live, S.uses(blocks), S.uses(L.joined(header, blocks)), S.join_all(header, rest),
        Equal.cong(List<&2, Nat>, Nat, x => L.count(x), L.in_use(L.joined(header, blocks)), L.in_use(blocks),
          L.joining_changes_no_block_in_use(header, blocks)),
        the_rest_tallies(live, S.uses(blocks), rest, S.join_all(header, rest),
          joining_all_tallies(header, rest, O.second_of_both(Nat.is_eq(live, S.uses(blocks)), S.tallied(rest), before)),
          before))

law a_new_pool_tallies:
  for +header: Nat
  for +size: Nat
  for +room: Nat
  for +rest: List<&2, S.Pool>
  for +before: {S.tallied(rest) == True{} : Bool}
  {S.tallied(S.Pool{1n, L.cut(header, Nil{}, size, room, Nil{})} <> rest) == True{} : Bool}

def a_new_pool_tallies(header, size, room, rest, before):
  a_pool_still_tallies(1n, 1n, S.uses(L.cut(header, Nil{}, size, room, Nil{})), rest,
    a_cut_block_counts_once(header, Nil{}, size, room, Nil{}), before)

law an_empty_pool_used_again_tallies:
  for +header: Nat
  for +size: Nat
  for +room: Nat
  for +pools: List<&2, S.Pool>
  for +before: {S.tallied(pools) == True{} : Bool}
  {S.tallied(S.reuse(L.cut(header, Nil{}, size, room, Nil{}), pools)) == True{} : Bool}

def an_empty_pool_used_again_tallies(header, size, room, pools, before):
  match pools:
    case Nil{}: {==}
    case S.Pool{0n, +blocks} <> +rest:
      a_new_pool_tallies(header, size, room, rest,
        O.second_of_both(Nat.is_eq(0n, S.uses(blocks)), S.tallied(rest), before))
    case S.Pool{1n+ +n, +blocks} <> +rest:
      the_rest_tallies(1n+n, S.uses(blocks), rest, S.reuse(L.cut(header, Nil{}, size, room, Nil{}), rest),
        an_empty_pool_used_again_tallies(header, size, room, rest,
          O.second_of_both(Nat.is_eq(1n+n, S.uses(blocks)), S.tallied(rest), before)), before)

def tally_after(answer: S.Answer) -> Bool:
  S.tallied(S.pools_of(S.after(answer)))

law either_tallies:
  for +placed: S.Placed
  for +pool: Nat
  for +large: List<&2, Nat>
  for +books: H.Books
  for +left: Nat
  for +joined: Nat
  for +onward: S.Answer
  for +one: {tallied_or(placed) == True{} : Bool}
  for +two: {tally_after(onward) == True{} : Bool}
  {tally_after(S.or_else(placed, pool, large, books, left, joined, onward)) == True{} : Bool}

def either_tallies(placed, pool, large, books, left, joined, onward, one, two):
  match placed:
    case S.Into{_, _}: one
    case S.Nowhere{}: two

law growing_tallies:
  for +count: Nat
  for +fits: Bool
  for +pool: Nat
  for +header: Nat
  for +size: Nat
  for +room: Nat
  for +pools: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +books: H.Books
  for +left: Nat
  for +joined: Nat
  for +onward: S.Answer
  for +before: {S.tallied(pools) == True{} : Bool}
  for +two: {tally_after(onward) == True{} : Bool}
  {tally_after(S.grow_or(count, fits, pool, L.cut(header, Nil{}, size, room, Nil{}), pools, large, books, left, joined,
    onward)) == True{} : Bool}

def growing_tallies(count, fits, pool, header, size, room, pools, large, books, left, joined, onward, before, two):
  match count fits:
    case 1n+_ _: an_empty_pool_used_again_tallies(header, size, room, pools, before)
    case 0n True{}: a_new_pool_tallies(header, size, room, pools, before)
    case 0n False{}: two

law keeping_some_tallies:
  for +pools: List<&2, S.Pool>
  for +count: Nat
  for +before: {S.tallied(pools) == True{} : Bool}
  {S.tallied(S.keep_empty(pools, count)) == True{} : Bool}

def keeping_some_tallies(pools, count, before):
  match pools count:
    case Nil{} _: {==}
    case S.Pool{0n, +blocks} <> +rest 0n:
      keeping_some_tallies(rest, 0n, O.second_of_both(Nat.is_eq(0n, S.uses(blocks)), S.tallied(rest), before))
    case S.Pool{0n, +blocks} <> +rest 1n+ +n:
      the_rest_tallies(0n, S.uses(blocks), rest, S.keep_empty(rest, n),
        keeping_some_tallies(rest, n, O.second_of_both(Nat.is_eq(0n, S.uses(blocks)), S.tallied(rest), before)), before)
    case S.Pool{1n+ +live, +blocks} <> +rest +n:
      the_rest_tallies(1n+live, S.uses(blocks), rest, S.keep_empty(rest, n),
        keeping_some_tallies(rest, n, O.second_of_both(Nat.is_eq(1n+live, S.uses(blocks)), S.tallied(rest), before)),
        before)

def freed_uses(checked: L.Checked, other: Nat) -> Nat:
  match checked:
    case L.Stopped{}: other
    case L.Freed{blocks}: 1n+S.uses(blocks)

law a_freed_or_kept_block_counts_for_none:
  for +keeps: Bool
  for +header: Nat
  for +before: List<&2, L.Block>
  for +bytes: Nat
  for +after: List<&2, L.Block>
  {S.uses(L.free_as(keeps, header, before, bytes, after)) == S.uses(L.whole(before, after)) : Nat}

def a_freed_or_kept_block_counts_for_none(keeps, header, before, bytes, after):
  match keeps:
    case True{}: a_block_not_in_use_counts_for_none(before, L.Kept{bytes} <> after, after, {==})
    case False{}: a_freed_block_counts_for_none(header, before, bytes, after)

law a_free_takes_one_use:
  for +header: Nat
  for +after: List<&2, L.Block>
  for +before: List<&2, L.Block>
  for +place: Nat
  for +keeps: Bool
  {freed_uses(L.free_at(header, after, before, place, keeps), S.uses(L.whole(before, after))) ==
    S.uses(L.whole(before, after)) : Nat}

def a_free_takes_one_use(header, after, before, place, keeps):
  match after place:
    case Nil{} _: {==}
    case L.Free{_} <> _ 0n: {==}
    case L.Kept{_} <> _ 0n: {==}
    case L.Used{+bytes} <> +rest 0n:
      Equal.trans(Nat, 1n+S.uses(L.free_as(keeps, header, before, bytes, rest)), 1n+S.uses(L.whole(before, rest)),
        S.uses(L.whole(before, L.Used{bytes} <> rest)),
        Equal.cong(Nat, Nat, x => 1n+x, S.uses(L.free_as(keeps, header, before, bytes, rest)),
          S.uses(L.whole(before, rest)), a_freed_or_kept_block_counts_for_none(keeps, header, before, bytes, rest)),
        Equal.sym(Nat, S.uses(L.whole(before, L.Used{bytes} <> rest)), 1n+S.uses(L.whole(before, rest)),
          one_more_in_use(before, bytes, rest)))
    case +block <> +rest 1n+ +n: a_free_takes_one_use(header, rest, block <> before, n, keeps)

def outcome_tallies(outcome: S.Outcome) -> Bool:
  match outcome:
    case S.Halted{}: True{}
    case S.Passed{pools, _}: S.tallied(pools)

law a_freed_pool_tallies:
  for +live: Nat
  for +checked: L.Checked
  for +count: Nat
  for +rest: List<&2, S.Pool>
  for +once: {freed_uses(checked, count) == count : Nat}
  for +before: {Bool.and(Nat.is_eq(live, count), S.tallied(rest)) == True{} : Bool}
  {outcome_tallies(S.freed_in(live, checked, rest)) == True{} : Bool}

def a_freed_pool_tallies(live, checked, count, rest, once, before):
  match live checked:
    case 0n _: {==}
    case 1n+_ L.Stopped{}: {==}
    case 1n+ +n L.Freed{+blocks}: a_pool_still_tallies(1n+n, count, 1n+S.uses(blocks), rest, once, before)

law a_later_free_tallies:
  for +live: Nat
  for +blocks: List<&2, L.Block>
  for +rest: List<&2, S.Pool>
  for +outcome: S.Outcome
  for +later: {outcome_tallies(outcome) == True{} : Bool}
  for +before: {Bool.and(Nat.is_eq(live, S.uses(blocks)), S.tallied(rest)) == True{} : Bool}
  {outcome_tallies(S.past(S.Pool{live, blocks}, outcome)) == True{} : Bool}

def a_later_free_tallies(live, blocks, rest, outcome, later, before):
  match outcome:
    case S.Halted{}: {==}
    case S.Passed{+pools, _}: the_rest_tallies(live, S.uses(blocks), rest, pools, later, before)

law a_free_tallies:
  for +header: Nat
  for +pools: List<&2, S.Pool>
  for +at: Nat
  for +place: Nat
  for +keeps: Bool
  for +before: {S.tallied(pools) == True{} : Bool}
  {outcome_tallies(S.free_in(header, pools, at, place, keeps)) == True{} : Bool}

def a_free_tallies(header, pools, at, place, keeps, before):
  match pools at:
    case Nil{} _: {==}
    case S.Pool{+live, +blocks} <> +rest 0n:
      a_freed_pool_tallies(live, L.free_at(header, blocks, Nil{}, place, keeps), S.uses(blocks), rest,
        a_free_takes_one_use(header, blocks, Nil{}, place, keeps), before)
    case S.Pool{+live, +blocks} <> +rest 1n+ +n:
      a_later_free_tallies(live, blocks, rest, S.free_in(header, rest, n, place, keeps),
        a_free_tallies(header, rest, n, place, keeps,
          O.second_of_both(Nat.is_eq(live, S.uses(blocks)), S.tallied(rest), before)), before)

law a_ledger_tallies:
  for +pools: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +ledger: H.Ledger
  for +before: {S.tallied(pools) == True{} : Bool}
  {S.tallied(S.pools_of(S.with_ledger(pools, large, ledger))) == True{} : Bool}

def a_ledger_tallies(pools, large, ledger, before):
  match ledger:
    case H.Ledger{+books, _}: keeping_some_tallies(pools, H.empties(books), before)

law a_finished_free_tallies:
  for +outcome: S.Outcome
  for +pool: Nat
  for +keep: Nat
  for +often: Nat
  for +pools: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +books: H.Books
  for +left: Nat
  for +one: {outcome_tallies(outcome) == True{} : Bool}
  for +before: {S.tallied(pools) == True{} : Bool}
  {S.tallied(S.pools_of(S.finish_free(outcome, pool, keep, often, pools, large, books, left))) == True{} : Bool}

def a_finished_free_tallies(outcome, pool, keep, often, pools, large, books, left, one, before):
  match outcome:
    case S.Halted{}: before
    case S.Passed{+changed, +emptied}:
      a_ledger_tallies(changed, large, H.count_free(pool, keep, often, S.empty_if(emptied, pool, keep, books), left), one)

law a_resized_block_counts_once:
  for +growth: L.Growth
  for +header: Nat
  for +before: List<&2, L.Block>
  for +size: Nat
  for +bytes: Nat
  for +after: List<&2, L.Block>
  for +same: {L.in_use(Block.left(growth, after)) == L.in_use(after) : List<&2, Nat>}
  {S.uses(L.resize_to(growth, header, before, size, bytes, after)) == S.uses(L.whole(before, L.Used{bytes} <> after)) : Nat}

def a_resized_block_counts_once(growth, header, before, size, bytes, after, same):
  match growth:
    case L.Stuck{}: {==}
    case L.Grown{_, +all, +rest}:
      Equal.trans(Nat, S.uses(L.cut(header, before, size, all, rest)), 1n+S.uses(L.whole(before, rest)),
        S.uses(L.whole(before, L.Used{bytes} <> after)), a_cut_block_counts_once(header, before, size, all, rest),
        Equal.trans(Nat, 1n+S.uses(L.whole(before, rest)), 1n+S.uses(L.whole(before, after)),
          S.uses(L.whole(before, L.Used{bytes} <> after)),
          Equal.cong(Nat, Nat, x => 1n+x, S.uses(L.whole(before, rest)), S.uses(L.whole(before, after)),
            a_block_not_in_use_counts_for_none(before, rest, after,
              Equal.cong(List<&2, Nat>, Nat, x => L.count(x), L.in_use(rest), L.in_use(after), same))),
          Equal.sym(Nat, S.uses(L.whole(before, L.Used{bytes} <> after)), 1n+S.uses(L.whole(before, after)),
            one_more_in_use(before, bytes, after))))

law a_resized_block_counts_the_same:
  for +header: Nat
  for +after: List<&2, L.Block>
  for +before: List<&2, L.Block>
  for +place: Nat
  for +size: Nat
  {S.uses(L.act_at(header, after, before, place, L.Resize{size})) == S.uses(L.whole(before, after)) : Nat}

def a_resized_block_counts_the_same(header, after, before, place, size):
  match after place:
    case Nil{} _: {==}
    case L.Free{_} <> _ 0n: {==}
    case L.Kept{_} <> _ 0n: {==}
    case L.Used{+bytes} <> +rest 0n:
      a_resized_block_counts_once(L.grow(header, size, rest, bytes), header, before, size, bytes, rest,
        Resize.growing_uses_nothing(header, size, rest, bytes))
    case +block <> +rest 1n+ +n: a_resized_block_counts_the_same(header, rest, block <> before, n, size)

law a_resize_tallies:
  for +header: Nat
  for +pools: List<&2, S.Pool>
  for +at: Nat
  for +place: Nat
  for +size: Nat
  for +before: {S.tallied(pools) == True{} : Bool}
  {S.tallied(S.resize_in(header, pools, at, place, size)) == True{} : Bool}

def a_resize_tallies(header, pools, at, place, size, before):
  match pools at:
    case Nil{} _: {==}
    case S.Pool{+live, +blocks} <> +rest 0n:
      a_pool_still_tallies(live, S.uses(blocks), S.uses(L.act_at(header, blocks, Nil{}, place, L.Resize{size})), rest,
        a_resized_block_counts_the_same(header, blocks, Nil{}, place, size), before)
    case S.Pool{+live, +blocks} <> +rest 1n+ +n:
      the_rest_tallies(live, S.uses(blocks), rest, S.resize_in(header, rest, n, place, size),
        a_resize_tallies(header, rest, n, place, size,
          O.second_of_both(Nat.is_eq(live, S.uses(blocks)), S.tallied(rest), before)), before)

law a_large_block_tallies:
  for +fits: Bool
  for +len: Nat
  for +pools: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +books: H.Books
  for +left: Nat
  for +before: {S.tallied(pools) == True{} : Bool}
  {tally_after(S.add_large(fits, len, pools, large, books, left)) == True{} : Bool}

def a_large_block_tallies(fits, len, pools, large, books, left, before):
  match fits:
    case True{}: keeping_some_tallies(pools, H.empties(books), before)
    case False{}: keeping_some_tallies(pools, H.empties(books), before)

law either_answer_tallies:
  for +fits: Bool
  for +heap: S.Heap
  for +before: {S.tallied(S.pools_of(heap)) == True{} : Bool}
  {tally_after(S.served_if(fits, heap)) == True{} : Bool}

def either_answer_tallies(fits, heap, before):
  match fits:
    case True{}: before
    case False{}: before

law a_step_tallies:
  for +header: Nat
  for +room: Nat
  for +most: Nat
  for +pool: Nat
  for +keep: Nat
  for +often: Nat
  for +change: S.Step
  for +heap: S.Heap
  for +before: {S.tallied(S.pools_of(heap)) == True{} : Bool}
  {tally_after(S.take_step(header, room, most, pool, keep, often, change, heap)) == True{} : Bool}

def a_step_tallies(header, room, most, pool, keep, often, change, heap, before):
  match change heap:
    case S.Small{+size, +reach, +exact, +picks} S.Heap{+pools, +large, +books, +left}:
      +want : S.Want = S.AtLeast{reach, size}
      +first = S.first_of(most, picks)
      +count = S.how_many(first)
      +some = S.join_picks(header, first, pools)
      +new = L.cut(header, Nil{}, size, room, Nil{})
      +last = S.last_try(header, pool, want, some, large, books, left)
      +third = S.join_first(header, pool, want, new, some, count, large, books, left)
      +tally = joins_tally(header, first, pools, before)
      +every = joining_all_tallies(header, some, tally)
      either_tallies(S.try_if(exact, S.try_pools(header, S.Exact{size}, pools)), pool, large, books, left, 0n,
        S.or_else(S.try_pools(header, want, pools), pool, large, books, left, 0n, third),
        a_try_if_tallies(exact, S.try_pools(header, S.Exact{size}, pools), a_try_tallies(header, S.Exact{size}, pools, before)),
        either_tallies(S.try_pools(header, want, pools), pool, large, books, left, 0n, third,
          a_try_tallies(header, want, pools, before),
          either_tallies(S.try_pools(header, want, some), pool, large, books, left, count,
            S.grow_or(H.empties(books), S.has_room(pool, books), pool, new, some, large, books, left, count, last),
            a_try_tallies(header, want, some, tally),
            growing_tallies(H.empties(books), S.has_room(pool, books), pool, header, size, room, some, large, books, left,
              count, last, tally,
              either_tallies(S.try_pools(header, want, S.join_all(header, some)), pool, large, books, left, S.kept_in(some),
                S.Refused{S.Heap{S.join_all(header, some), large, books, left}},
                a_try_tallies(header, want, S.join_all(header, some), every), every)))))
    case S.Large{+len} S.Heap{+pools, +large, +books, +left}:
      a_large_block_tallies(H.rises(pool, len, books), len, pools, large, H.rise(pool, keep, len, books), left, before)
    case S.FreeSmall{+at, +place, +keeps} S.Heap{+pools, +large, +books, +left}:
      a_finished_free_tallies(S.free_in(header, pools, at, place, keeps), pool, keep, often, pools, large, books, left,
        a_free_tallies(header, pools, at, place, keeps, before), before)
    case S.FreeLarge{_} S.Heap{_, _, _, _}: before
    case S.Resize{+at, +place, +size} S.Heap{+pools, +large, +books, +left}:
      either_answer_tallies(S.resizes_in(header, pools, at, place, size),
        S.Heap{S.resize_in(header, pools, at, place, size), large, books, left},
        a_resize_tallies(header, pools, at, place, size, before))
    case S.Settle{} S.Heap{+pools, _, +books, _}:
      keeping_some_tallies(pools, H.empties(H.settle(pool, keep, books)), before)
    case S.Trim{} S.Heap{+pools, _, +books, _}: keeping_some_tallies(pools, H.empties(H.trim(books)), before)
    case S.Cap{+top} S.Heap{+pools, _, +books, _}:
      keeping_some_tallies(pools, H.empties(H.cap(pool, keep, top, books)), before)

law a_history_tallies:
  for +header: Nat
  for +room: Nat
  for +most: Nat
  for +pool: Nat
  for +keep: Nat
  for +often: Nat
  for +steps: List<&2, S.Step>
  for +heap: S.Heap
  for +before: {S.tallied(S.pools_of(heap)) == True{} : Bool}
  {S.tallied(S.pools_of(S.run(S.Shape{header, room, most, H.Shape{pool, keep, often}}, steps, heap))) == True{} : Bool}

def a_history_tallies(header, room, most, pool, keep, often, steps, heap, before):
  match steps:
    case Nil{}: before
    case +change <> +rest:
      a_history_tallies(header, room, most, pool, keep, often, rest,
        S.after(S.take_step(header, room, most, pool, keep, often, change, heap)),
        a_step_tallies(header, room, most, pool, keep, often, change, heap, before))

def S.a_pool_counts_its_blocks_in_use(shape, top, steps):
  match shape:
    case S.Shape{+header, +room, +most, H.Shape{+pool, +keep, +often}}:
      a_history_tallies(header, room, most, pool, keep, often, steps,
        S.start(S.Shape{header, room, most, H.Shape{pool, keep, often}}, top), {==})
