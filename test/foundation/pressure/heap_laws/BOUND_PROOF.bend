import Base
import ./LAWS.bend as L
import ./HOLD.bend as H
import ./SERVE.bend as S
import ./HOLD_PROOF.bend as P
import ./PEAK_PROOF.bend as K
import ./RESIZE_PROOF.bend as Resize
import ./ORDER.bend as O

# Either the three bounds of HOLD.bend, or no more held than a limit.
def fine(which: Bool, +pool: Nat, +keep: Nat, +limit: Nat, +books: H.Books) -> Bool:
  match which:
    case True{}: P.sound(pool, keep, books)
    case False{}: Nat.is_le(H.held(pool, books), limit)

law an_act_is_fine:
  for +which: Bool
  for +pool: Nat
  for +keep: Nat
  for +limit: Nat
  for +act: H.Act
  for +books: H.Books
  for +above: {Bool.or(which, Nat.is_le(H.top(books), limit)) == True{} : Bool}
  for +before: {fine(which, pool, keep, limit, books) == True{} : Bool}
  {fine(which, pool, keep, limit, H.act_on(pool, keep, act, books)) == True{} : Bool}

def an_act_is_fine(which, pool, keep, limit, act, books, above, before):
  match which:
    case True{}: P.an_act_is_right(pool, keep, act, books, before)
    case False{}: K.an_act_is_within(pool, keep, act, books, limit, above, before)

law a_counted_free_is_fine:
  for +which: Bool
  for +pool: Nat
  for +keep: Nat
  for +often: Nat
  for +limit: Nat
  for +books: H.Books
  for +left: Nat
  for +before: {fine(which, pool, keep, limit, books) == True{} : Bool}
  {fine(which, pool, keep, limit, H.books_of(H.count_free(pool, keep, often, books, left))) == True{} : Bool}

def a_counted_free_is_fine(which, pool, keep, often, limit, books, left, before):
  match which left:
    case True{} +left: P.counting_a_free_is_right(pool, keep, often, books, left, before)
    case False{} 0n: K.a_lower_peak_is_within(pool, keep, books, limit, before)
    case False{} 1n+_: before

def fine_after(+which: Bool, +pool: Nat, +keep: Nat, +limit: Nat, answer: S.Answer) -> Bool:
  fine(which, pool, keep, limit, S.books_of(S.after(answer)))

law an_open_is_fine:
  for +opened: Bool
  for +which: Bool
  for +pool: Nat
  for +keep: Nat
  for +limit: Nat
  for +books: H.Books
  for +before: {fine(which, pool, keep, limit, books) == True{} : Bool}
  for +more: {fine(which, pool, keep, limit, H.open(pool, books)) == True{} : Bool}
  {fine(which, pool, keep, limit, S.open_if(opened, pool, books)) == True{} : Bool}

def an_open_is_fine(opened, which, pool, keep, limit, books, before, more):
  match opened:
    case True{}: more
    case False{}: before

law either_is_fine:
  for +placed: S.Placed
  for +which: Bool
  for +pool: Nat
  for +keep: Nat
  for +limit: Nat
  for +large: List<&2, Nat>
  for +books: H.Books
  for +left: Nat
  for +joined: Nat
  for +onward: S.Answer
  for +before: {fine(which, pool, keep, limit, books) == True{} : Bool}
  for +more: {fine(which, pool, keep, limit, H.open(pool, books)) == True{} : Bool}
  for +later: {fine_after(which, pool, keep, limit, onward) == True{} : Bool}
  {fine_after(which, pool, keep, limit, S.or_else(placed, pool, large, books, left, joined, onward)) == True{} : Bool}

def either_is_fine(placed, which, pool, keep, limit, large, books, left, joined, onward, before, more, later):
  match placed:
    case S.Nowhere{}: later
    case S.Into{_, +opened}: an_open_is_fine(opened, which, pool, keep, limit, books, before, more)

law growing_is_fine:
  for +count: Nat
  for +fits: Bool
  for +which: Bool
  for +pool: Nat
  for +keep: Nat
  for +limit: Nat
  for +new: List<&2, L.Block>
  for +pools: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +books: H.Books
  for +left: Nat
  for +joined: Nat
  for +onward: S.Answer
  for +more: {fine(which, pool, keep, limit, H.open(pool, books)) == True{} : Bool}
  for +grown: {fine(which, pool, keep, limit, H.grow(pool, books)) == True{} : Bool}
  for +later: {fine_after(which, pool, keep, limit, onward) == True{} : Bool}
  {fine_after(which, pool, keep, limit, S.grow_or(count, fits, pool, new, pools, large, books, left, joined, onward)) ==
    True{} : Bool}

def growing_is_fine(count, fits, which, pool, keep, limit, new, pools, large, books, left, joined, onward, more, grown,
  later):
  match count fits:
    case 1n+_ _: more
    case 0n True{}: grown
    case 0n False{}: later

law a_large_block_is_fine:
  for +fits: Bool
  for +which: Bool
  for +pool: Nat
  for +keep: Nat
  for +limit: Nat
  for +len: Nat
  for +pools: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +books: H.Books
  for +left: Nat
  for +before: {fine(which, pool, keep, limit, books) == True{} : Bool}
  {fine_after(which, pool, keep, limit, S.add_large(fits, len, pools, large, books, left)) == True{} : Bool}

def a_large_block_is_fine(fits, which, pool, keep, limit, len, pools, large, books, left, before):
  match fits:
    case True{}: before
    case False{}: before

law an_emptied_pool_is_fine:
  for +emptied: Bool
  for +which: Bool
  for +pool: Nat
  for +keep: Nat
  for +limit: Nat
  for +books: H.Books
  for +before: {fine(which, pool, keep, limit, books) == True{} : Bool}
  for +fewer: {fine(which, pool, keep, limit, H.empty(pool, keep, books)) == True{} : Bool}
  {fine(which, pool, keep, limit, S.empty_if(emptied, pool, keep, books)) == True{} : Bool}

def an_emptied_pool_is_fine(emptied, which, pool, keep, limit, books, before, fewer):
  match emptied:
    case True{}: fewer
    case False{}: before

law a_ledger_is_fine:
  for +ledger: H.Ledger
  for +which: Bool
  for +pool: Nat
  for +keep: Nat
  for +limit: Nat
  for +pools: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +before: {fine(which, pool, keep, limit, H.books_of(ledger)) == True{} : Bool}
  {fine(which, pool, keep, limit, S.books_of(S.with_ledger(pools, large, ledger))) == True{} : Bool}

def a_ledger_is_fine(ledger, which, pool, keep, limit, pools, large, before):
  match ledger:
    case H.Ledger{_, _}: before

law a_finished_free_is_fine:
  for +outcome: S.Outcome
  for +which: Bool
  for +pool: Nat
  for +keep: Nat
  for +often: Nat
  for +limit: Nat
  for +pools: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +books: H.Books
  for +left: Nat
  for +before: {fine(which, pool, keep, limit, books) == True{} : Bool}
  for +fewer: {fine(which, pool, keep, limit, H.empty(pool, keep, books)) == True{} : Bool}
  {fine(which, pool, keep, limit, S.books_of(S.finish_free(outcome, pool, keep, often, pools, large, books, left))) ==
    True{} : Bool}

def a_finished_free_is_fine(outcome, which, pool, keep, often, limit, pools, large, books, left, before, fewer):
  match outcome:
    case S.Halted{}: before
    case S.Passed{+changed, +emptied}:
      +now = S.empty_if(emptied, pool, keep, books)
      a_ledger_is_fine(H.count_free(pool, keep, often, now, left), which, pool, keep, limit, changed, large,
        a_counted_free_is_fine(which, pool, keep, often, limit, now, left,
          an_emptied_pool_is_fine(emptied, which, pool, keep, limit, books, before, fewer)))

law a_step_is_fine:
  for +which: Bool
  for +header: Nat
  for +room: Nat
  for +most: Nat
  for +pool: Nat
  for +keep: Nat
  for +often: Nat
  for +limit: Nat
  for +change: S.Step
  for +heap: S.Heap
  for +above: {Bool.or(which, Nat.is_le(H.top(S.books_of(heap)), limit)) == True{} : Bool}
  for +before: {fine(which, pool, keep, limit, S.books_of(heap)) == True{} : Bool}
  {fine_after(which, pool, keep, limit, S.take_step(header, room, most, pool, keep, often, change, heap)) == True{} : Bool}

def a_step_is_fine(which, header, room, most, pool, keep, often, limit, change, heap, above, before):
  match change heap:
    case S.Small{+size, +reach, +exact, +picks} S.Heap{+pools, +large, +books, +left}:
      +want : S.Want = S.AtLeast{reach, size}
      +first = S.first_of(most, picks)
      +count = S.how_many(first)
      +some = S.join_picks(header, first, pools)
      +new = L.cut(header, Nil{}, size, room, Nil{})
      +last = S.last_try(header, pool, want, some, large, books, left)
      +third = S.join_first(header, pool, want, new, some, count, large, books, left)
      +more = an_act_is_fine(which, pool, keep, limit, H.Open{}, books, above, before)
      +grown = an_act_is_fine(which, pool, keep, limit, H.Grow{}, books, above, before)
      either_is_fine(S.try_if(exact, S.try_pools(header, S.Exact{size}, pools)), which, pool, keep, limit, large, books,
        left, 0n, S.or_else(S.try_pools(header, want, pools), pool, large, books, left, 0n, third), before, more,
        either_is_fine(S.try_pools(header, want, pools), which, pool, keep, limit, large, books, left, 0n, third, before,
          more,
          either_is_fine(S.try_pools(header, want, some), which, pool, keep, limit, large, books, left, count,
            S.grow_or(H.empties(books), S.has_room(pool, books), pool, new, some, large, books, left, count, last), before,
            more,
            growing_is_fine(H.empties(books), S.has_room(pool, books), which, pool, keep, limit, new, some, large, books,
              left, count, last, more, grown,
              either_is_fine(S.try_pools(header, want, S.join_all(header, some)), which, pool, keep, limit, large, books,
                left, S.kept_in(some), S.Refused{S.Heap{S.join_all(header, some), large, books, left}}, before, more,
                before)))))
    case S.Large{+len} S.Heap{+pools, +large, +books, +left}:
      a_large_block_is_fine(H.rises(pool, len, books), which, pool, keep, limit, len, pools, large,
        H.rise(pool, keep, len, books), left, an_act_is_fine(which, pool, keep, limit, H.Rise{len}, books, above, before))
    case S.FreeSmall{+at, +place, +keeps} S.Heap{+pools, +large, +books, +left}:
      a_finished_free_is_fine(S.free_in(header, pools, at, place, keeps), which, pool, keep, often, limit, pools, large,
        books, left, before, an_act_is_fine(which, pool, keep, limit, H.Empty{}, books, above, before))
    case S.FreeLarge{+at} S.Heap{_, +large, +books, _}:
      an_act_is_fine(which, pool, keep, limit, H.Fall{S.size_at(large, at)}, books, above, before)
    case S.Resize{+at, +place, +size} S.Heap{+pools, +large, +books, +left}:
      +fits = S.resizes_in(header, pools, at, place, size)
      +then : S.Heap = S.Heap{S.resize_in(header, pools, at, place, size), large, books, left}
      %Equal.sym(S.Heap, S.after(S.served_if(fits, then)), then, Resize.either_answer_leaves_the_heap(fits, then)) : {
        fine(which, pool, keep, limit, S.books_of(_)) == True{} : Bool}
      before
    case S.Settle{} S.Heap{_, _, +books, _}: an_act_is_fine(which, pool, keep, limit, H.Settle{}, books, above, before)
    case S.Trim{} S.Heap{_, _, +books, _}: an_act_is_fine(which, pool, keep, limit, H.Trim{}, books, above, before)
    case S.Cap{+top} S.Heap{_, _, +books, _}: an_act_is_fine(which, pool, keep, limit, H.Cap{top}, books, above, before)

def S.no_step_takes_a_heap_past_its_ceiling(shape, change, heap):
  match shape:
    case S.Shape{+header, +room, +most, H.Shape{+pool, +keep, +often}}:
      +books = S.books_of(heap)
      a_step_is_fine(False{}, header, room, most, pool, keep, often, Nat.max(H.top(books), H.held(pool, books)), change,
        heap, O.first_is_no_more_than_the_larger(H.top(books), H.held(pool, books)),
        O.second_is_no_more_than_the_larger(H.top(books), H.held(pool, books)))

law a_history_is_sound:
  for +header: Nat
  for +room: Nat
  for +most: Nat
  for +pool: Nat
  for +keep: Nat
  for +often: Nat
  for +steps: List<&2, S.Step>
  for +heap: S.Heap
  for +before: {P.sound(pool, keep, S.books_of(heap)) == True{} : Bool}
  {P.sound(pool, keep, S.books_of(S.run(S.Shape{header, room, most, H.Shape{pool, keep, often}}, steps, heap))) ==
    True{} : Bool}

def a_history_is_sound(header, room, most, pool, keep, often, steps, heap, before):
  match steps:
    case Nil{}: before
    case +change <> +rest:
      a_history_is_sound(header, room, most, pool, keep, often, rest,
        S.after(S.take_step(header, room, most, pool, keep, often, change, heap)),
        a_step_is_fine(True{}, header, room, most, pool, keep, often, 0n, change, heap, {==}, before))

law a_heap_starts_sound:
  for +pool: Nat
  for +keep: Nat
  for +top: Nat
  {P.sound(pool, keep, H.Books{0n, 0n, top, 0n}) == True{} : Bool}

def a_heap_starts_sound(pool, keep, top): P.no_empty_pool_is_right(pool, keep, 0n, top, 0n, {==})

law sound_books_are_within_bounds:
  for +pool: Nat
  for +keep: Nat
  for +books: H.Books
  for +before: {P.sound(pool, keep, books) == True{} : Bool}
  {S.within_bounds(pool, keep, books) == True{} : Bool}

def sound_books_are_within_bounds(pool, keep, books, before):
  match books:
    case H.Books{_, _, _, _}: before

def S.a_heap_with_its_blocks_keeps_its_bounds(shape, top, steps):
  match shape:
    case S.Shape{+header, +room, +most, H.Shape{+pool, +keep, +often}}:
      +it : S.Shape = S.Shape{header, room, most, H.Shape{pool, keep, often}}
      sound_books_are_within_bounds(pool, keep, S.books_of(S.run(it, steps, S.start(it, top))),
        a_history_is_sound(header, room, most, pool, keep, often, steps, S.start(it, top),
          a_heap_starts_sound(pool, keep, top)))

# A large request is told the truth.

law one_more_pool_of_room:
  for +pool: Nat
  for +count: Nat
  for +bytes: Nat
  for +most: Nat
  for +under: P.le(H.with(pool, bytes, 1n+count), most)
  {Nat.add(Nat.sub(most, H.with(pool, bytes, 1n+count)), Nat.mul(1n+count, pool)) ==
    Nat.add(Nat.sub(most, H.with(pool, bytes, count)), Nat.mul(count, pool)) : Nat}

law a_pool_goes_last:
  for +pool: Nat
  for +count: Nat
  for +bytes: Nat
  {Nat.add(H.with(pool, bytes, count), pool) == H.with(pool, bytes, 1n+count) : Nat}

def a_pool_goes_last(pool, count, bytes):
  +rest = Nat.mul(count, pool)
  Equal.trans(Nat, Nat.add(Nat.add(bytes, rest), pool), Nat.add(bytes, Nat.add(rest, pool)),
    Nat.add(bytes, Nat.add(pool, rest)), O.sum_associates(bytes, rest, pool),
    Equal.cong(Nat, Nat, x => Nat.add(bytes, x), Nat.add(rest, pool), Nat.add(pool, rest), O.sum_commutes(rest, pool)))

def one_more_pool_of_room(pool, count, bytes, most, under):
  +rest = Nat.mul(count, pool)
  +had = H.with(pool, bytes, count)
  +all = H.with(pool, bytes, 1n+count)
  +last = a_pool_goes_last(pool, count, bytes)
  Equal.trans(Nat, Nat.add(Nat.sub(most, all), Nat.add(pool, rest)), Nat.add(Nat.add(Nat.sub(most, all), pool), rest),
    Nat.add(Nat.sub(most, had), rest),
    Equal.sym(Nat, Nat.add(Nat.add(Nat.sub(most, all), pool), rest), Nat.add(Nat.sub(most, all), Nat.add(pool, rest)),
      O.sum_associates(Nat.sub(most, all), pool, rest)),
    Equal.cong(Nat, Nat, x => Nat.add(x, rest), Nat.add(Nat.sub(most, all), pool), Nat.sub(most, had),
      Equal.trans(Nat, Nat.add(Nat.sub(most, all), pool), Nat.add(Nat.sub(most, Nat.add(had, pool)), pool),
        Nat.sub(most, had),
        Equal.cong(Nat, Nat, x => Nat.add(Nat.sub(most, x), pool), all, Nat.add(had, pool),
          Equal.sym(Nat, Nat.add(had, pool), all, last)),
        O.room_comes_back(had, pool, most, P.as_much(Nat.add(had, pool), all, most, last, under)))))

law a_kept_pool_leaves_the_room:
  for +first: Bool
  for +pool: Nat
  for +count: Nat
  for +fewer: Nat
  for +bytes: Nat
  for +most: Nat
  for +more: Nat
  for +told: {Nat.is_le(more, Nat.sub(most, H.with(pool, bytes, 1n+count))) == first : Bool}
  for +later: {Nat.is_le(more, Nat.sub(most, H.with(pool, bytes, fewer))) ==
    Nat.is_le(more, Nat.add(Nat.sub(most, H.with(pool, bytes, 1n+count)), Nat.mul(1n+count, pool))) : Bool}
  {Nat.is_le(more, Nat.sub(most, H.with(pool, bytes, H.pick(first, 1n+count, fewer)))) ==
    Nat.is_le(more, Nat.add(Nat.sub(most, H.with(pool, bytes, 1n+count)), Nat.mul(1n+count, pool))) : Bool}

def a_kept_pool_leaves_the_room(first, pool, count, fewer, bytes, most, more, told, later):
  match first:
    case False{}: later
    case True{}:
      +had = Nat.sub(most, H.with(pool, bytes, 1n+count))
      +all = Nat.add(had, Nat.mul(1n+count, pool))
      Equal.trans(Bool, Nat.is_le(more, had), True{}, Nat.is_le(more, all), told,
        Equal.sym(Bool, Nat.is_le(more, all), True{},
          O.onward(more, had, all, told, O.more_is_more(had, Nat.mul(1n+count, pool)))))

law under_with_one_fewer:
  for +count: Nat
  for +pool: Nat
  for +bytes: Nat
  for +most: Nat
  for +under: P.le(H.with(pool, bytes, 1n+count), most)
  {H.none_or(count, Nat.is_le(H.with(pool, bytes, count), most)) == True{} : Bool}

def under_with_one_fewer(count, pool, bytes, most, under):
  P.under_or_none(count, Nat.is_le(H.with(pool, bytes, count), most),
    O.onward(H.with(pool, bytes, count), H.with(pool, bytes, 1n+count), most, P.one_fewer(pool, bytes, count), under))

law a_large_block_fits:
  for +pool: Nat
  for +count: Nat
  for +bytes: Nat
  for +most: Nat
  for +more: Nat
  for +under: {H.none_or(count, Nat.is_le(H.with(pool, bytes, count), most)) == True{} : Bool}
  {Nat.is_le(more, Nat.sub(most, H.with(pool, bytes, H.room_for(pool, count, bytes, most, more)))) ==
    Nat.is_le(more, Nat.add(Nat.sub(most, H.with(pool, bytes, count)), Nat.mul(count, pool))) : Bool}

def a_large_block_fits(pool, count, bytes, most, more, under):
  match count:
    case 0n:
      +room = Nat.sub(most, H.with(pool, bytes, 0n))
      Equal.cong(Nat, Bool, x => Nat.is_le(more, x), room, Nat.add(room, 0n),
        Equal.sym(Nat, Nat.add(room, 0n), room, O.nothing_more(room)))
    case 1n+ +n:
      +left = H.room_for(pool, n, bytes, most, more)
      +one = Nat.add(Nat.sub(most, H.with(pool, bytes, n)), Nat.mul(n, pool))
      +two = Nat.add(Nat.sub(most, H.with(pool, bytes, 1n+n)), Nat.mul(1n+n, pool))
      a_kept_pool_leaves_the_room(Nat.is_le(more, Nat.sub(most, H.with(pool, bytes, 1n+n))), pool, n, left, bytes, most,
        more, {==},
        Equal.trans(Bool, Nat.is_le(more, Nat.sub(most, H.with(pool, bytes, left))), Nat.is_le(more, one),
          Nat.is_le(more, two),
          a_large_block_fits(pool, n, bytes, most, more, under_with_one_fewer(n, pool, bytes, most, under)),
          Equal.cong(Nat, Bool, x => Nat.is_le(more, x), one, two,
            Equal.sym(Nat, two, one, one_more_pool_of_room(pool, n, bytes, most, under)))))

law a_large_block_is_refused:
  for +fits: Bool
  for +len: Nat
  for +pools: List<&2, S.Pool>
  for +large: List<&2, Nat>
  for +books: H.Books
  for +left: Nat
  {S.refused(S.add_large(fits, len, pools, large, books, left)) == Bool.not(fits) : Bool}

def a_large_block_is_refused(fits, len, pools, large, books, left):
  match fits:
    case True{}: {==}
    case False{}: {==}

law a_large_request_is_told:
  for +pool: Nat
  for +keep: Nat
  for +len: Nat
  for +heap: S.Heap
  for +before: {P.sound(pool, keep, S.books_of(heap)) == True{} : Bool}
  {S.refused(S.alloc_large(pool, keep, len, heap)) == Bool.not(S.places_large(pool, len, S.books_of(heap))) : Bool}

def a_large_request_is_told(pool, keep, len, heap, before):
  match heap:
    case S.Heap{+pools, +large, H.Books{+bytes, +count, +top, +high}, +left}:
      +books : H.Books = H.Books{bytes, count, top, high}
      Equal.trans(Bool, S.refused(S.alloc_large(pool, keep, len, S.Heap{pools, large, books, left})),
        Bool.not(H.rises(pool, len, books)), Bool.not(S.places_large(pool, len, books)),
        a_large_block_is_refused(H.rises(pool, len, books), len, pools, large, H.rise(pool, keep, len, books), left),
        Equal.cong(Bool, Bool, x => Bool.not(x), H.rises(pool, len, books), S.places_large(pool, len, books),
          a_large_block_fits(pool, count, bytes, top, len, P.kept_part(pool, keep, bytes, count, top, high, before))))

def S.a_heap_says_whether_it_serves_a_large_request(shape, top, steps, len):
  match shape:
    case S.Shape{+header, +room, +most, H.Shape{+pool, +keep, +often}}:
      +it : S.Shape = S.Shape{header, room, most, H.Shape{pool, keep, often}}
      a_large_request_is_told(pool, keep, len, S.run(it, steps, S.start(it, top)),
        a_history_is_sound(header, room, most, pool, keep, often, steps, S.start(it, top),
          a_heap_starts_sound(pool, keep, top)))
