import Base
import ./HOLD.bend as H
import ./ORDER.bend as O

def le(a: Nat, b: Nat) -> Data:
  {Nat.is_le(a, b) == True{} : Bool}

law both:
  for +a: Bool
  for +b: Bool
  for +one: {a == True{} : Bool}
  for +two: {b == True{} : Bool}
  {Bool.and(a, b) == True{} : Bool}

def both(a, b, one, two):
  match a:
    case True{}: two
    case False{}: one

law one_fewer:
  for +pool: Nat
  for +bytes: Nat
  for +count: Nat
  le(H.with(pool, bytes, count), H.with(pool, bytes, 1n+count))

def one_fewer(pool, bytes, count):
  O.both_grow(bytes, Nat.mul(count, pool), bytes, Nat.add(pool, Nat.mul(count, pool)), O.same(bytes),
    O.more_before(pool, Nat.mul(count, pool)))

law none_still_holds:
  for +pool: Nat
  for +bytes: Nat
  for +count: Nat
  le(bytes, H.with(pool, bytes, count))

def none_still_holds(pool, bytes, count): O.more_is_more(bytes, Nat.mul(count, pool))

# A pool that opens or empties leaves what the heap holds as it was.
law an_opened_pool_is_still_held:
  for +pool: Nat
  for +bytes: Nat
  for +count: Nat
  {H.with(pool, Nat.add(bytes, pool), count) == H.with(pool, bytes, 1n+count) : Nat}

def an_opened_pool_is_still_held(pool, bytes, count): O.sum_associates(bytes, pool, Nat.mul(count, pool))

law an_emptied_pool_is_still_held:
  for +pool: Nat
  for +bytes: Nat
  for +count: Nat
  for +in_use: le(pool, bytes)
  {H.with(pool, Nat.sub(bytes, pool), 1n+count) == H.with(pool, bytes, count) : Nat}

def an_emptied_pool_is_still_held(pool, bytes, count, in_use):
  Equal.trans(Nat, H.with(pool, Nat.sub(bytes, pool), 1n+count), H.with(pool, Nat.add(Nat.sub(bytes, pool), pool), count),
    H.with(pool, bytes, count),
    Equal.sym(Nat, H.with(pool, Nat.add(Nat.sub(bytes, pool), pool), count),
      H.with(pool, Nat.sub(bytes, pool), 1n+count), an_opened_pool_is_still_held(pool, Nat.sub(bytes, pool), count)),
    Equal.cong(Nat, Nat, x => H.with(pool, x, count), Nat.add(Nat.sub(bytes, pool), pool), bytes,
      O.room_and_part(pool, bytes, in_use)))

law as_much:
  for +a: Nat
  for +b: Nat
  for +limit: Nat
  for +equal: {a == b : Nat}
  for +fits: le(b, limit)
  le(a, limit)

def as_much(a, b, limit, equal, fits):
  %Equal.sym(Nat, a, b, equal) : {Nat.is_le(_, limit) == True{} : Bool}
  fits

# What books keep true: the peak covers the bytes in use, what the heap holds
# is within its peak and what it may keep, and a heap with an empty pool is
# under its ceiling.
def right(+pool: Nat, +keep: Nat, +bytes: Nat, +count: Nat, +most: Nat, +high: Nat) -> Bool:
  Bool.and(Nat.is_le(bytes, high),
    Bool.and(Nat.is_le(H.with(pool, bytes, count), Nat.add(high, keep)),
      H.none_or(count, Nat.is_le(H.with(pool, bytes, count), most))))

def sound(+pool: Nat, +keep: Nat, books: H.Books) -> Bool:
  match books:
    case H.Books{bytes, count, most, high}: right(pool, keep, bytes, count, most, high)

law peak_part:
  for +pool: Nat
  for +keep: Nat
  for +bytes: Nat
  for +count: Nat
  for +most: Nat
  for +high: Nat
  for +before: {right(pool, keep, bytes, count, most, high) == True{} : Bool}
  le(bytes, high)

def peak_part(pool, keep, bytes, count, most, high, before):
  O.first_of_both(Nat.is_le(bytes, high),
    Bool.and(Nat.is_le(H.with(pool, bytes, count), Nat.add(high, keep)),
      H.none_or(count, Nat.is_le(H.with(pool, bytes, count), most))), before)

law held_part:
  for +pool: Nat
  for +keep: Nat
  for +bytes: Nat
  for +count: Nat
  for +most: Nat
  for +high: Nat
  for +before: {right(pool, keep, bytes, count, most, high) == True{} : Bool}
  le(H.with(pool, bytes, count), Nat.add(high, keep))

def held_part(pool, keep, bytes, count, most, high, before):
  +kept = H.none_or(count, Nat.is_le(H.with(pool, bytes, count), most))
  +within = Nat.is_le(H.with(pool, bytes, count), Nat.add(high, keep))
  O.first_of_both(within, kept, O.second_of_both(Nat.is_le(bytes, high), Bool.and(within, kept), before))

law kept_part:
  for +pool: Nat
  for +keep: Nat
  for +bytes: Nat
  for +count: Nat
  for +most: Nat
  for +high: Nat
  for +before: {right(pool, keep, bytes, count, most, high) == True{} : Bool}
  {H.none_or(count, Nat.is_le(H.with(pool, bytes, count), most)) == True{} : Bool}

def kept_part(pool, keep, bytes, count, most, high, before):
  +kept = H.none_or(count, Nat.is_le(H.with(pool, bytes, count), most))
  +within = Nat.is_le(H.with(pool, bytes, count), Nat.add(high, keep))
  O.second_of_both(within, kept, O.second_of_both(Nat.is_le(bytes, high), Bool.and(within, kept), before))

law all_three:
  for +pool: Nat
  for +keep: Nat
  for +bytes: Nat
  for +count: Nat
  for +most: Nat
  for +high: Nat
  for +one: le(bytes, high)
  for +two: le(H.with(pool, bytes, count), Nat.add(high, keep))
  for +three: {H.none_or(count, Nat.is_le(H.with(pool, bytes, count), most)) == True{} : Bool}
  {right(pool, keep, bytes, count, most, high) == True{} : Bool}

def all_three(pool, keep, bytes, count, most, high, one, two, three):
  +kept = H.none_or(count, Nat.is_le(H.with(pool, bytes, count), most))
  +within = Nat.is_le(H.with(pool, bytes, count), Nat.add(high, keep))
  both(Nat.is_le(bytes, high), Bool.and(within, kept), one, both(within, kept, two, three))

law under_or_none:
  for +count: Nat
  for +fits: Bool
  for +yes: {fits == True{} : Bool}
  {H.none_or(count, fits) == True{} : Bool}

def under_or_none(count, fits, yes):
  match count:
    case 0n: {==}
    case 1n+_: yes

law no_empty_pool_is_right:
  for +pool: Nat
  for +keep: Nat
  for +bytes: Nat
  for +most: Nat
  for +high: Nat
  for +under: le(bytes, high)
  {right(pool, keep, bytes, 0n, most, high) == True{} : Bool}

def no_empty_pool_is_right(pool, keep, bytes, most, high, under):
  all_three(pool, keep, bytes, 0n, most, high, under,
    as_much(Nat.add(bytes, 0n), bytes, Nat.add(high, keep), O.nothing_more(bytes),
      O.onward(bytes, high, Nat.add(high, keep), under, O.more_is_more(high, keep))), {==})

law one_fewer_is_right:
  for +pool: Nat
  for +keep: Nat
  for +bytes: Nat
  for +count: Nat
  for +most: Nat
  for +high: Nat
  for +before: {right(pool, keep, bytes, 1n+count, most, high) == True{} : Bool}
  {right(pool, keep, bytes, count, most, high) == True{} : Bool}

def one_fewer_is_right(pool, keep, bytes, count, most, high, before):
  +less = one_fewer(pool, bytes, count)
  +here = H.with(pool, bytes, count)
  +there = H.with(pool, bytes, 1n+count)
  all_three(pool, keep, bytes, count, most, high, peak_part(pool, keep, bytes, 1n+count, most, high, before),
    O.onward(here, there, Nat.add(high, keep), less, held_part(pool, keep, bytes, 1n+count, most, high, before)),
    under_or_none(count, Nat.is_le(here, most),
      O.onward(here, there, most, less, kept_part(pool, keep, bytes, 1n+count, most, high, before))))

law a_kept_pool_is_right:
  for +first: Bool
  for +pool: Nat
  for +keep: Nat
  for +bytes: Nat
  for +count: Nat
  for +fewer: Nat
  for +most: Nat
  for +high: Nat
  for +under: le(bytes, high)
  for +told: {H.may_hold(H.with(pool, bytes, 1n+count), most, high, keep) == first : Bool}
  for +onward: {right(pool, keep, bytes, fewer, most, high) == True{} : Bool}
  {right(pool, keep, bytes, H.pick(first, 1n+count, fewer), most, high) == True{} : Bool}

def a_kept_pool_is_right(first, pool, keep, bytes, count, fewer, most, high, under, told, onward):
  match first:
    case False{}: onward
    case True{}:
      +here = H.with(pool, bytes, 1n+count)
      all_three(pool, keep, bytes, 1n+count, most, high, under,
        O.second_of_both(Nat.is_le(here, most), Nat.is_le(here, Nat.add(high, keep)), told),
        O.first_of_both(Nat.is_le(here, most), Nat.is_le(here, Nat.add(high, keep)), told))

law shedding_is_right:
  for +pool: Nat
  for +keep: Nat
  for +count: Nat
  for +bytes: Nat
  for +most: Nat
  for +high: Nat
  for +under: le(bytes, high)
  {right(pool, keep, bytes, H.shed(pool, keep, count, bytes, most, high), most, high) == True{} : Bool}

def shedding_is_right(pool, keep, count, bytes, most, high, under):
  match count:
    case 0n: no_empty_pool_is_right(pool, keep, bytes, most, high, under)
    case 1n+ +n:
      a_kept_pool_is_right(H.may_hold(H.with(pool, bytes, 1n+n), most, high, keep), pool, keep, bytes, n,
        H.shed(pool, keep, n, bytes, most, high), most, high, under, {==},
        shedding_is_right(pool, keep, n, bytes, most, high, under))

law either_is_right:
  for +first: Bool
  for +pool: Nat
  for +keep: Nat
  for +bytes: Nat
  for +one: Nat
  for +two: Nat
  for +most: Nat
  for +high: Nat
  for +here: {right(pool, keep, bytes, one, most, high) == True{} : Bool}
  for +there: {right(pool, keep, bytes, two, most, high) == True{} : Bool}
  {right(pool, keep, bytes, H.pick(first, one, two), most, high) == True{} : Bool}

def either_is_right(first, pool, keep, bytes, one, two, most, high, here, there):
  match first:
    case True{}: here
    case False{}: there

law making_room_is_right:
  for +pool: Nat
  for +count: Nat
  for +keep: Nat
  for +bytes: Nat
  for +most: Nat
  for +high: Nat
  for +more: Nat
  for +before: {right(pool, keep, bytes, count, most, high) == True{} : Bool}
  {right(pool, keep, bytes, H.room_for(pool, count, bytes, most, more), most, high) == True{} : Bool}

def making_room_is_right(pool, count, keep, bytes, most, high, more, before):
  match count:
    case 0n: before
    case 1n+ +n:
      either_is_right(Nat.is_le(more, Nat.sub(most, H.with(pool, bytes, 1n+n))), pool, keep, bytes, 1n+n,
        H.room_for(pool, n, bytes, most, more), most, high, before,
        making_room_is_right(pool, n, keep, bytes, most, high, more,
          one_fewer_is_right(pool, keep, bytes, n, most, high, before)))

law opening_is_right:
  for +pool: Nat
  for +keep: Nat
  for +books: H.Books
  for +before: {sound(pool, keep, books) == True{} : Bool}
  {sound(pool, keep, H.open(pool, books)) == True{} : Bool}

def opening_is_right(pool, keep, books, before):
  match books:
    case H.Books{_, 0n, _, _}: before
    case H.Books{+bytes, 1n+ +count, +most, +high}:
      +more = Nat.add(bytes, pool)
      +new = Nat.max(high, more)
      +there = H.with(pool, bytes, 1n+count)
      all_three(pool, keep, more, count, most, new, O.second_is_no_more_than_the_larger(high, more),
        as_much(H.with(pool, more, count), there, Nat.add(new, keep), an_opened_pool_is_still_held(pool, bytes, count),
          O.onward(there, Nat.add(high, keep), Nat.add(new, keep),
            held_part(pool, keep, bytes, 1n+count, most, high, before),
            O.both_grow(high, keep, new, keep, O.first_is_no_more_than_the_larger(high, more), O.same(keep)))),
        under_or_none(count, Nat.is_le(H.with(pool, more, count), most),
          as_much(H.with(pool, more, count), there, most, an_opened_pool_is_still_held(pool, bytes, count),
            kept_part(pool, keep, bytes, 1n+count, most, high, before))))

law taking_a_pool_is_right:
  for +fits: Bool
  for +pool: Nat
  for +keep: Nat
  for +bytes: Nat
  for +most: Nat
  for +high: Nat
  for +before: {right(pool, keep, bytes, 0n, most, high) == True{} : Bool}
  {sound(pool, keep, H.grow_if(fits, pool, bytes, most, high)) == True{} : Bool}

def taking_a_pool_is_right(fits, pool, keep, bytes, most, high, before):
  match fits:
    case False{}: before
    case True{}:
      no_empty_pool_is_right(pool, keep, Nat.add(bytes, pool), most, Nat.max(high, Nat.add(bytes, pool)),
        O.second_is_no_more_than_the_larger(high, Nat.add(bytes, pool)))

law growing_is_right:
  for +pool: Nat
  for +keep: Nat
  for +books: H.Books
  for +before: {sound(pool, keep, books) == True{} : Bool}
  {sound(pool, keep, H.grow(pool, books)) == True{} : Bool}

def growing_is_right(pool, keep, books, before):
  match books:
    case H.Books{+bytes, 1n+ +count, +most, +high}:
      opening_is_right(pool, keep, H.Books{bytes, 1n+count, most, high}, before)
    case H.Books{+bytes, 0n, +most, +high}:
      taking_a_pool_is_right(Nat.is_le(pool, Nat.sub(most, bytes)), pool, keep, bytes, most, high, before)

law giving_back_is_right:
  for +under: Bool
  for +pool: Nat
  for +keep: Nat
  for +bytes: Nat
  for +count: Nat
  for +most: Nat
  for +high: Nat
  for +told: {Nat.is_le(H.with(pool, bytes, 1n+count), most) == under : Bool}
  for +low: le(bytes, high)
  for +within: le(H.with(pool, bytes, 1n+count), Nat.add(high, keep))
  {sound(pool, keep, H.shed_unless(under, pool, keep, bytes, 1n+count, most, high)) == True{} : Bool}

def giving_back_is_right(under, pool, keep, bytes, count, most, high, told, low, within):
  match under:
    case True{}: all_three(pool, keep, bytes, 1n+count, most, high, low, within, told)
    case False{}: shedding_is_right(pool, keep, 1n+count, bytes, most, high, low)

law emptying_is_right:
  for +in_use: Bool
  for +pool: Nat
  for +keep: Nat
  for +bytes: Nat
  for +count: Nat
  for +most: Nat
  for +high: Nat
  for +told: {Nat.is_le(pool, bytes) == in_use : Bool}
  for +before: {right(pool, keep, bytes, count, most, high) == True{} : Bool}
  {sound(pool, keep, H.empty_if(in_use, pool, keep, bytes, count, most, high)) == True{} : Bool}

def emptying_is_right(in_use, pool, keep, bytes, count, most, high, told, before):
  match in_use:
    case False{}: before
    case True{}:
      +less = Nat.sub(bytes, pool)
      giving_back_is_right(Nat.is_le(H.with(pool, less, 1n+count), most), pool, keep, less, count, most, high, {==},
        O.onward(less, bytes, high, O.less_is_less(bytes, pool), peak_part(pool, keep, bytes, count, most, high, before)),
        as_much(H.with(pool, less, 1n+count), H.with(pool, bytes, count), Nat.add(high, keep),
          an_emptied_pool_is_still_held(pool, bytes, count, told),
          held_part(pool, keep, bytes, count, most, high, before)))

law rising_is_right:
  for +fits: Bool
  for +pool: Nat
  for +keep: Nat
  for +more: Nat
  for +bytes: Nat
  for +count: Nat
  for +most: Nat
  for +high: Nat
  for +before: {right(pool, keep, bytes, count, most, high) == True{} : Bool}
  {sound(pool, keep, H.rise_if(fits, pool, keep, more, bytes, count, most, high)) == True{} : Bool}

def rising_is_right(fits, pool, keep, more, bytes, count, most, high, before):
  match fits:
    case False{}: before
    case True{}:
      shedding_is_right(pool, keep, count, Nat.add(bytes, more), most, Nat.max(high, Nat.add(bytes, more)),
        O.second_is_no_more_than_the_larger(high, Nat.add(bytes, more)))

law a_rise_or_none_is_right:
  for +fits: Bool
  for +pool: Nat
  for +keep: Nat
  for +risen: H.Books
  for +books: H.Books
  for +one: {sound(pool, keep, risen) == True{} : Bool}
  for +two: {sound(pool, keep, books) == True{} : Bool}
  {sound(pool, keep, H.unless_refused(fits, risen, books)) == True{} : Bool}

def a_rise_or_none_is_right(fits, pool, keep, risen, books, one, two):
  match fits:
    case True{}: one
    case False{}: two

law refused_or_not_the_books_stay:
  for +fits: Bool
  for +risen: H.Books
  for +books: H.Books
  {H.unless_refused(fits, books, H.unless_refused(fits, risen, books)) == books : H.Books}

def refused_or_not_the_books_stay(fits, risen, books):
  match fits:
    case True{}: {==}
    case False{}: {==}

def H.a_refused_large_block_changes_nothing(pool, keep, more, books):
  match books:
    case H.Books{+bytes, +count, +most, +high}:
      +left = H.room_for(pool, count, bytes, most, more)
      refused_or_not_the_books_stay(Nat.is_le(more, Nat.sub(most, H.with(pool, bytes, left))),
        H.rise_in(pool, keep, more, bytes, left, most, high), H.Books{bytes, count, most, high})

law fewer_bytes_in_use:
  for +pool: Nat
  for +bytes: Nat
  for +less: Nat
  for +count: Nat
  le(H.with(pool, Nat.sub(bytes, less), count), H.with(pool, bytes, count))

def fewer_bytes_in_use(pool, bytes, less, count):
  +rest = Nat.mul(count, pool)
  O.both_grow(Nat.sub(bytes, less), rest, bytes, rest, O.less_is_less(bytes, less), O.same(rest))

law falling_is_right:
  for +pool: Nat
  for +keep: Nat
  for +less: Nat
  for +books: H.Books
  for +before: {sound(pool, keep, books) == True{} : Bool}
  {sound(pool, keep, H.fall(less, books)) == True{} : Bool}

def falling_is_right(pool, keep, less, books, before):
  match books:
    case H.Books{+bytes, 0n, +most, +high}:
      no_empty_pool_is_right(pool, keep, Nat.sub(bytes, less), most, high,
        O.onward(Nat.sub(bytes, less), bytes, high, O.less_is_less(bytes, less),
          peak_part(pool, keep, bytes, 0n, most, high, before)))
    case H.Books{+bytes, 1n+ +n, +most, +high}:
      +count : Nat = 1n+n
      +rest = Nat.sub(bytes, less)
      +fewer = fewer_bytes_in_use(pool, bytes, less, count)
      all_three(pool, keep, rest, count, most, high,
        O.onward(rest, bytes, high, O.less_is_less(bytes, less), peak_part(pool, keep, bytes, count, most, high, before)),
        O.onward(H.with(pool, rest, count), H.with(pool, bytes, count), Nat.add(high, keep), fewer,
          held_part(pool, keep, bytes, count, most, high, before)),
        O.onward(H.with(pool, rest, count), H.with(pool, bytes, count), most, fewer,
          kept_part(pool, keep, bytes, count, most, high, before)))

law an_act_is_right:
  for +pool: Nat
  for +keep: Nat
  for +act: H.Act
  for +books: H.Books
  for +before: {sound(pool, keep, books) == True{} : Bool}
  {sound(pool, keep, H.act_on(pool, keep, act, books)) == True{} : Bool}

def an_act_is_right(pool, keep, act, books, before):
  match act books:
    case H.Open{} +all: opening_is_right(pool, keep, all, before)
    case H.Grow{} +all: growing_is_right(pool, keep, all, before)
    case H.Empty{} H.Books{+bytes, +count, +most, +high}:
      emptying_is_right(Nat.is_le(pool, bytes), pool, keep, bytes, count, most, high, {==}, before)
    case H.Rise{+more} H.Books{+bytes, +count, +most, +high}:
      +left = H.room_for(pool, count, bytes, most, more)
      +fits = Nat.is_le(more, Nat.sub(most, H.with(pool, bytes, left)))
      a_rise_or_none_is_right(fits, pool, keep, H.rise_if(fits, pool, keep, more, bytes, left, most, high),
        H.Books{bytes, count, most, high},
        rising_is_right(fits, pool, keep, more, bytes, left, most, high,
          making_room_is_right(pool, count, keep, bytes, most, high, more, before)), before)
    case H.Fall{+less} +all: falling_is_right(pool, keep, less, all, before)
    case H.Settle{} H.Books{+bytes, +count, +most, _}:
      shedding_is_right(pool, keep, count, bytes, most, bytes, O.same(bytes))
    case H.Trim{} H.Books{+bytes, _, +most, _}: no_empty_pool_is_right(pool, keep, bytes, most, bytes, O.same(bytes))
    case H.Cap{+now} H.Books{+bytes, +count, +most, +high}:
      shedding_is_right(pool, keep, count, bytes, now, high, peak_part(pool, keep, bytes, count, most, high, before))

law a_lower_peak_is_right:
  for +pool: Nat
  for +keep: Nat
  for +books: H.Books
  {sound(pool, keep, H.lower(pool, keep, books)) == True{} : Bool}

def a_lower_peak_is_right(pool, keep, books):
  match books:
    case H.Books{+bytes, +count, +most, +high}:
      shedding_is_right(pool, keep, count, bytes, most, Nat.max(Nat.sub(high, pool), bytes),
        O.second_is_no_more_than_the_larger(Nat.sub(high, pool), bytes))

law counting_a_free_is_right:
  for +pool: Nat
  for +keep: Nat
  for +often: Nat
  for +books: H.Books
  for +left: Nat
  for +before: {sound(pool, keep, books) == True{} : Bool}
  {sound(pool, keep, H.books_of(H.count_free(pool, keep, often, books, left))) == True{} : Bool}

def counting_a_free_is_right(pool, keep, often, books, left, before):
  match left:
    case 0n: a_lower_peak_is_right(pool, keep, books)
    case 1n+_: before

law a_move_is_right:
  for +pool: Nat
  for +keep: Nat
  for +often: Nat
  for +one: H.Move
  for +ledger: H.Ledger
  for +before: {sound(pool, keep, H.books_of(ledger)) == True{} : Bool}
  {sound(pool, keep, H.books_of(H.move(H.Shape{pool, keep, often}, one, ledger))) == True{} : Bool}

def a_move_is_right(pool, keep, often, one, ledger, before):
  match one ledger:
    case H.Do{+act} H.Ledger{+books, _}: an_act_is_right(pool, keep, act, books, before)
    case H.Free{} H.Ledger{+books, +left}: counting_a_free_is_right(pool, keep, often, books, left, before)

law a_history_is_right:
  for +pool: Nat
  for +keep: Nat
  for +often: Nat
  for +moves: List<&2, H.Move>
  for +ledger: H.Ledger
  for +before: {sound(pool, keep, H.books_of(ledger)) == True{} : Bool}
  {sound(pool, keep, H.books_of(H.run(H.Shape{pool, keep, often}, moves, ledger))) == True{} : Bool}

def a_history_is_right(pool, keep, often, moves, ledger, before):
  match moves:
    case Nil{}: before
    case +one <> +rest:
      a_history_is_right(pool, keep, often, rest, H.move(H.Shape{pool, keep, often}, one, ledger),
        a_move_is_right(pool, keep, often, one, ledger, before))

law every_history_is_right:
  for +pool: Nat
  for +keep: Nat
  for +often: Nat
  for +most: Nat
  for +moves: List<&2, H.Move>
  {sound(pool, keep, H.books_of(H.run(H.Shape{pool, keep, often}, moves, H.start(H.Shape{pool, keep, often}, most)))) ==
    True{} : Bool}

def every_history_is_right(pool, keep, often, most, moves):
  a_history_is_right(pool, keep, often, moves, H.start(H.Shape{pool, keep, often}, most),
    no_empty_pool_is_right(pool, keep, 0n, most, 0n, {==}))

law books_peak:
  for +pool: Nat
  for +keep: Nat
  for +books: H.Books
  for +before: {sound(pool, keep, books) == True{} : Bool}
  le(H.used(books), H.peak(books))

def books_peak(pool, keep, books, before):
  match books:
    case H.Books{+bytes, +count, +most, +high}: peak_part(pool, keep, bytes, count, most, high, before)

law books_held:
  for +pool: Nat
  for +keep: Nat
  for +books: H.Books
  for +before: {sound(pool, keep, books) == True{} : Bool}
  le(H.held(pool, books), Nat.add(H.peak(books), keep))

def books_held(pool, keep, books, before):
  match books:
    case H.Books{+bytes, +count, +most, +high}: held_part(pool, keep, bytes, count, most, high, before)

law books_kept:
  for +pool: Nat
  for +keep: Nat
  for +books: H.Books
  for +before: {sound(pool, keep, books) == True{} : Bool}
  {H.none_or(H.empties(books), Nat.is_le(H.held(pool, books), H.top(books))) == True{} : Bool}

def books_kept(pool, keep, books, before):
  match books:
    case H.Books{+bytes, +count, +most, +high}: kept_part(pool, keep, bytes, count, most, high, before)

def H.the_peak_is_no_less_than_the_bytes_in_use(shape, most, moves):
  match shape:
    case H.Shape{+pool, +keep, +often}:
      books_peak(pool, keep, H.books_of(H.run(H.Shape{pool, keep, often}, moves, H.start(H.Shape{pool, keep, often}, most))),
        every_history_is_right(pool, keep, often, most, moves))

def H.a_heap_holds_no_more_than_its_peak_and_what_it_may_keep(shape, most, moves):
  match shape:
    case H.Shape{+pool, +keep, +often}:
      books_held(pool, keep, H.books_of(H.run(H.Shape{pool, keep, often}, moves, H.start(H.Shape{pool, keep, often}, most))),
        every_history_is_right(pool, keep, often, most, moves))

def H.a_heap_over_its_ceiling_keeps_no_empty_pool(shape, most, moves):
  match shape:
    case H.Shape{+pool, +keep, +often}:
      books_kept(pool, keep, H.books_of(H.run(H.Shape{pool, keep, often}, moves, H.start(H.Shape{pool, keep, often}, most))),
        every_history_is_right(pool, keep, often, most, moves))
