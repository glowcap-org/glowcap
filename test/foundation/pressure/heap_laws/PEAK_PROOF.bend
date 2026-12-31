import Base
import ./HOLD.bend as H
import ./HOLD_PROOF.bend as P
import ./ORDER.bend as O

# What the heap holds stays under any limit that is over its ceiling and over
# what it held.

law either_is_within:
  for +first: Bool
  for +pool: Nat
  for +bytes: Nat
  for +one: Nat
  for +two: Nat
  for +limit: Nat
  for +here: P.le(H.with(pool, bytes, one), limit)
  for +there: P.le(H.with(pool, bytes, two), limit)
  P.le(H.with(pool, bytes, H.pick(first, one, two)), limit)

def either_is_within(first, pool, bytes, one, two, limit, here, there):
  match first:
    case True{}: here
    case False{}: there

law shedding_is_within:
  for +pool: Nat
  for +count: Nat
  for +keep: Nat
  for +bytes: Nat
  for +most: Nat
  for +high: Nat
  for +limit: Nat
  for +fits: P.le(H.with(pool, bytes, count), limit)
  P.le(H.with(pool, bytes, H.shed(pool, keep, count, bytes, most, high)), limit)

def shedding_is_within(pool, count, keep, bytes, most, high, limit, fits):
  match count:
    case 0n: fits
    case 1n+ +n:
      either_is_within(H.may_hold(H.with(pool, bytes, 1n+n), most, high, keep), pool, bytes, 1n+n,
        H.shed(pool, keep, n, bytes, most, high), limit, fits,
        shedding_is_within(pool, n, keep, bytes, most, high, limit,
          O.onward(H.with(pool, bytes, n), H.with(pool, bytes, 1n+n), limit, P.one_fewer(pool, bytes, n), fits)))

law making_room_is_within:
  for +pool: Nat
  for +count: Nat
  for +bytes: Nat
  for +most: Nat
  for +more: Nat
  for +limit: Nat
  for +fits: P.le(H.with(pool, bytes, count), limit)
  P.le(H.with(pool, bytes, H.room_for(pool, count, bytes, most, more)), limit)

def making_room_is_within(pool, count, bytes, most, more, limit, fits):
  match count:
    case 0n: fits
    case 1n+ +n:
      either_is_within(Nat.is_le(more, Nat.sub(most, H.with(pool, bytes, 1n+n))), pool, bytes, 1n+n,
        H.room_for(pool, n, bytes, most, more), limit, fits,
        making_room_is_within(pool, n, bytes, most, more, limit,
          O.onward(H.with(pool, bytes, n), H.with(pool, bytes, 1n+n), limit, P.one_fewer(pool, bytes, n), fits)))

law opening_is_within:
  for +pool: Nat
  for +books: H.Books
  for +limit: Nat
  for +fits: P.le(H.held(pool, books), limit)
  P.le(H.held(pool, H.open(pool, books)), limit)

def opening_is_within(pool, books, limit, fits):
  match books:
    case H.Books{_, 0n, _, _}: fits
    case H.Books{+bytes, 1n+ +count, _, _}:
      P.as_much(H.with(pool, Nat.add(bytes, pool), count), H.with(pool, bytes, 1n+count), limit,
        P.an_opened_pool_is_still_held(pool, bytes, count), fits)

law taking_a_pool_is_within:
  for +room: Bool
  for +pool: Nat
  for +bytes: Nat
  for +most: Nat
  for +high: Nat
  for +limit: Nat
  for +told: {Nat.is_le(pool, Nat.sub(most, bytes)) == room : Bool}
  for +above: P.le(most, limit)
  for +fits: P.le(Nat.add(bytes, 0n), limit)
  P.le(H.held(pool, H.grow_if(room, pool, bytes, most, high)), limit)

def taking_a_pool_is_within(room, pool, bytes, most, high, limit, told, above, fits):
  match room:
    case False{}: fits
    case True{}:
      P.as_much(Nat.add(Nat.add(bytes, pool), 0n), Nat.add(bytes, pool), limit, O.nothing_more(Nat.add(bytes, pool)),
        O.fits_under(bytes, pool, most, limit, told, above,
          O.onward(bytes, Nat.add(bytes, 0n), limit, O.more_is_more(bytes, 0n), fits)))

law growing_is_within:
  for +pool: Nat
  for +books: H.Books
  for +limit: Nat
  for +above: P.le(H.top(books), limit)
  for +fits: P.le(H.held(pool, books), limit)
  P.le(H.held(pool, H.grow(pool, books)), limit)

def growing_is_within(pool, books, limit, above, fits):
  match books:
    case H.Books{+bytes, 1n+ +count, +most, +high}:
      opening_is_within(pool, H.Books{bytes, 1n+count, most, high}, limit, fits)
    case H.Books{+bytes, 0n, +most, +high}:
      taking_a_pool_is_within(Nat.is_le(pool, Nat.sub(most, bytes)), pool, bytes, most, high, limit, {==}, above, fits)

law giving_back_is_within:
  for +under: Bool
  for +pool: Nat
  for +keep: Nat
  for +bytes: Nat
  for +count: Nat
  for +most: Nat
  for +high: Nat
  for +limit: Nat
  for +fits: P.le(H.with(pool, bytes, count), limit)
  P.le(H.held(pool, H.shed_unless(under, pool, keep, bytes, count, most, high)), limit)

def giving_back_is_within(under, pool, keep, bytes, count, most, high, limit, fits):
  match under:
    case True{}: fits
    case False{}: shedding_is_within(pool, count, keep, bytes, most, high, limit, fits)

law emptying_is_within:
  for +in_use: Bool
  for +pool: Nat
  for +keep: Nat
  for +bytes: Nat
  for +count: Nat
  for +most: Nat
  for +high: Nat
  for +limit: Nat
  for +told: {Nat.is_le(pool, bytes) == in_use : Bool}
  for +fits: P.le(H.with(pool, bytes, count), limit)
  P.le(H.held(pool, H.empty_if(in_use, pool, keep, bytes, count, most, high)), limit)

def emptying_is_within(in_use, pool, keep, bytes, count, most, high, limit, told, fits):
  match in_use:
    case False{}: fits
    case True{}:
      +less = Nat.sub(bytes, pool)
      giving_back_is_within(Nat.is_le(H.with(pool, less, 1n+count), most), pool, keep, less, 1n+count, most, high, limit,
        P.as_much(H.with(pool, less, 1n+count), H.with(pool, bytes, count), limit,
          P.an_emptied_pool_is_still_held(pool, bytes, count, told), fits))

law a_rise_is_a_sum:
  for +pool: Nat
  for +bytes: Nat
  for +more: Nat
  for +count: Nat
  {H.with(pool, Nat.add(bytes, more), count) == Nat.add(H.with(pool, bytes, count), more) : Nat}

def a_rise_is_a_sum(pool, bytes, more, count):
  +rest = Nat.mul(count, pool)
  Equal.trans(Nat, Nat.add(Nat.add(bytes, more), rest), Nat.add(bytes, Nat.add(rest, more)),
    Nat.add(Nat.add(bytes, rest), more),
    Equal.trans(Nat, Nat.add(Nat.add(bytes, more), rest), Nat.add(bytes, Nat.add(more, rest)),
      Nat.add(bytes, Nat.add(rest, more)), O.sum_associates(bytes, more, rest),
      Equal.cong(Nat, Nat, x => Nat.add(bytes, x), Nat.add(more, rest), Nat.add(rest, more), O.sum_commutes(more, rest))),
    Equal.sym(Nat, Nat.add(Nat.add(bytes, rest), more), Nat.add(bytes, Nat.add(rest, more)),
      O.sum_associates(bytes, rest, more)))

law a_rise_or_none_is_within:
  for +room: Bool
  for +pool: Nat
  for +risen: H.Books
  for +books: H.Books
  for +limit: Nat
  for +one: P.le(H.held(pool, risen), limit)
  for +two: P.le(H.held(pool, books), limit)
  P.le(H.held(pool, H.unless_refused(room, risen, books)), limit)

def a_rise_or_none_is_within(room, pool, risen, books, limit, one, two):
  match room:
    case True{}: one
    case False{}: two

law rising_is_within:
  for +room: Bool
  for +pool: Nat
  for +keep: Nat
  for +more: Nat
  for +bytes: Nat
  for +count: Nat
  for +most: Nat
  for +high: Nat
  for +limit: Nat
  for +told: {Nat.is_le(more, Nat.sub(most, H.with(pool, bytes, count))) == room : Bool}
  for +above: P.le(most, limit)
  for +fits: P.le(H.with(pool, bytes, count), limit)
  P.le(H.held(pool, H.rise_if(room, pool, keep, more, bytes, count, most, high)), limit)

def rising_is_within(room, pool, keep, more, bytes, count, most, high, limit, told, above, fits):
  match room:
    case False{}: fits
    case True{}:
      shedding_is_within(pool, count, keep, Nat.add(bytes, more), most, Nat.max(high, Nat.add(bytes, more)), limit,
        P.as_much(H.with(pool, Nat.add(bytes, more), count), Nat.add(H.with(pool, bytes, count), more), limit,
          a_rise_is_a_sum(pool, bytes, more, count),
          O.fits_under(H.with(pool, bytes, count), more, most, limit, told, above, fits)))

law an_act_is_within:
  for +pool: Nat
  for +keep: Nat
  for +act: H.Act
  for +books: H.Books
  for +limit: Nat
  for +above: P.le(H.top(books), limit)
  for +fits: P.le(H.held(pool, books), limit)
  P.le(H.held(pool, H.act_on(pool, keep, act, books)), limit)

def an_act_is_within(pool, keep, act, books, limit, above, fits):
  match act books:
    case H.Open{} +all: opening_is_within(pool, all, limit, fits)
    case H.Grow{} +all: growing_is_within(pool, all, limit, above, fits)
    case H.Empty{} H.Books{+bytes, +count, +most, +high}:
      emptying_is_within(Nat.is_le(pool, bytes), pool, keep, bytes, count, most, high, limit, {==}, fits)
    case H.Rise{+more} H.Books{+bytes, +count, +most, +high}:
      +left = H.room_for(pool, count, bytes, most, more)
      +room = Nat.is_le(more, Nat.sub(most, H.with(pool, bytes, left)))
      a_rise_or_none_is_within(room, pool, H.rise_if(room, pool, keep, more, bytes, left, most, high),
        H.Books{bytes, count, most, high}, limit,
        rising_is_within(room, pool, keep, more, bytes, left, most, high, limit, {==}, above,
          making_room_is_within(pool, count, bytes, most, more, limit, fits)), fits)
    case H.Fall{+less} H.Books{+bytes, +count, _, _}:
      O.onward(H.with(pool, Nat.sub(bytes, less), count), H.with(pool, bytes, count), limit,
        P.fewer_bytes_in_use(pool, bytes, less, count), fits)
    case H.Settle{} H.Books{+bytes, +count, +most, _}: shedding_is_within(pool, count, keep, bytes, most, bytes, limit, fits)
    case H.Trim{} H.Books{+bytes, +count, _, _}:
      P.as_much(Nat.add(bytes, 0n), bytes, limit, O.nothing_more(bytes),
        O.onward(bytes, H.with(pool, bytes, count), limit, P.none_still_holds(pool, bytes, count), fits))
    case H.Cap{+now} H.Books{+bytes, +count, _, +high}: shedding_is_within(pool, count, keep, bytes, now, high, limit, fits)

def H.no_act_takes_a_heap_past_its_ceiling(pool, keep, act, books):
  an_act_is_within(pool, keep, act, books, Nat.max(H.top(books), H.held(pool, books)),
    O.first_is_no_more_than_the_larger(H.top(books), H.held(pool, books)),
    O.second_is_no_more_than_the_larger(H.top(books), H.held(pool, books)))

law the_ceiling_stays:
  for +pool: Nat
  for +keep: Nat
  for +act: H.Act
  for +books: H.Books
  for +limit: Nat
  for +above: P.le(H.top(books), limit)
  for +sets: {H.sets_within(limit, H.Do{act}) == True{} : Bool}
  P.le(H.top(H.act_on(pool, keep, act, books)), limit)

law a_taken_pool_keeps_the_ceiling:
  for +room: Bool
  for +pool: Nat
  for +bytes: Nat
  for +most: Nat
  for +high: Nat
  {H.top(H.grow_if(room, pool, bytes, most, high)) == most : Nat}

def a_taken_pool_keeps_the_ceiling(room, pool, bytes, most, high):
  match room:
    case True{}: {==}
    case False{}: {==}

law a_given_pool_keeps_the_ceiling:
  for +under: Bool
  for +pool: Nat
  for +keep: Nat
  for +bytes: Nat
  for +count: Nat
  for +most: Nat
  for +high: Nat
  {H.top(H.shed_unless(under, pool, keep, bytes, count, most, high)) == most : Nat}

def a_given_pool_keeps_the_ceiling(under, pool, keep, bytes, count, most, high):
  match under:
    case True{}: {==}
    case False{}: {==}

law an_emptied_pool_keeps_the_ceiling:
  for +in_use: Bool
  for +pool: Nat
  for +keep: Nat
  for +bytes: Nat
  for +count: Nat
  for +most: Nat
  for +high: Nat
  {H.top(H.empty_if(in_use, pool, keep, bytes, count, most, high)) == most : Nat}

def an_emptied_pool_keeps_the_ceiling(in_use, pool, keep, bytes, count, most, high):
  match in_use:
    case False{}: {==}
    case True{}:
      +less = Nat.sub(bytes, pool)
      a_given_pool_keeps_the_ceiling(Nat.is_le(H.with(pool, less, 1n+count), most), pool, keep, less, 1n+count, most, high)

law a_rise_or_none_keeps_the_ceiling:
  for +room: Bool
  for +risen: H.Books
  for +books: H.Books
  for +most: Nat
  for +one: {H.top(risen) == most : Nat}
  for +two: {H.top(books) == most : Nat}
  {H.top(H.unless_refused(room, risen, books)) == most : Nat}

def a_rise_or_none_keeps_the_ceiling(room, risen, books, most, one, two):
  match room:
    case True{}: one
    case False{}: two

law a_rise_keeps_the_ceiling:
  for +room: Bool
  for +pool: Nat
  for +keep: Nat
  for +more: Nat
  for +bytes: Nat
  for +count: Nat
  for +most: Nat
  for +high: Nat
  {H.top(H.rise_if(room, pool, keep, more, bytes, count, most, high)) == most : Nat}

def a_rise_keeps_the_ceiling(room, pool, keep, more, bytes, count, most, high):
  match room:
    case True{}: {==}
    case False{}: {==}

def the_ceiling_stays(pool, keep, act, books, limit, above, sets):
  match act books:
    case H.Open{} H.Books{_, 0n, _, _}: above
    case H.Open{} H.Books{_, 1n+_, _, _}: above
    case H.Grow{} H.Books{_, 1n+_, _, _}: above
    case H.Grow{} H.Books{+bytes, 0n, +most, +high}:
      +fits = Nat.is_le(pool, Nat.sub(most, bytes))
      P.as_much(H.top(H.grow_if(fits, pool, bytes, most, high)), most, limit,
        a_taken_pool_keeps_the_ceiling(fits, pool, bytes, most, high), above)
    case H.Empty{} H.Books{+bytes, +count, +most, +high}:
      +in_use = Nat.is_le(pool, bytes)
      P.as_much(H.top(H.empty_if(in_use, pool, keep, bytes, count, most, high)), most, limit,
        an_emptied_pool_keeps_the_ceiling(in_use, pool, keep, bytes, count, most, high), above)
    case H.Rise{+more} H.Books{+bytes, +count, +most, +high}:
      +left = H.room_for(pool, count, bytes, most, more)
      +fits = Nat.is_le(more, Nat.sub(most, H.with(pool, bytes, left)))
      +risen : H.Books = H.rise_if(fits, pool, keep, more, bytes, left, most, high)
      P.as_much(H.top(H.unless_refused(fits, risen, H.Books{bytes, count, most, high})), most, limit,
        a_rise_or_none_keeps_the_ceiling(fits, risen, H.Books{bytes, count, most, high}, most,
          a_rise_keeps_the_ceiling(fits, pool, keep, more, bytes, left, most, high), {==}), above)
    case H.Fall{_} H.Books{_, _, _, _}: above
    case H.Settle{} H.Books{_, _, _, _}: above
    case H.Trim{} H.Books{_, _, _, _}: above
    case H.Cap{_} H.Books{_, _, _, _}: sets

law a_lower_peak_is_within:
  for +pool: Nat
  for +keep: Nat
  for +books: H.Books
  for +limit: Nat
  for +fits: P.le(H.held(pool, books), limit)
  P.le(H.held(pool, H.lower(pool, keep, books)), limit)

def a_lower_peak_is_within(pool, keep, books, limit, fits):
  match books:
    case H.Books{+bytes, +count, +most, +high}:
      shedding_is_within(pool, count, keep, bytes, most, Nat.max(Nat.sub(high, pool), bytes), limit, fits)

law a_lower_peak_keeps_the_ceiling:
  for +pool: Nat
  for +keep: Nat
  for +books: H.Books
  {H.top(H.lower(pool, keep, books)) == H.top(books) : Nat}

def a_lower_peak_keeps_the_ceiling(pool, keep, books):
  match books:
    case H.Books{_, _, _, _}: {==}

law a_history_is_within:
  for +pool: Nat
  for +keep: Nat
  for +often: Nat
  for +limit: Nat
  for +moves: List<&2, H.Move>
  for +books: H.Books
  for +left: Nat
  for +above: P.le(H.top(books), limit)
  for +fits: P.le(H.held(pool, books), limit)
  for +caps: {H.caps_within(limit, moves) == True{} : Bool}
  P.le(H.held(pool, H.books_of(H.run(H.Shape{pool, keep, often}, moves, H.Ledger{books, left}))), limit)

def a_history_is_within(pool, keep, often, limit, moves, books, left, above, fits, caps):
  match moves left:
    case Nil{} _: fits
    case H.Do{+act} <> +rest +n:
      +sets = H.sets_within(limit, H.Do{act})
      +later = H.caps_within(limit, rest)
      a_history_is_within(pool, keep, often, limit, rest, H.act_on(pool, keep, act, books), n,
        the_ceiling_stays(pool, keep, act, books, limit, above, O.first_of_both(sets, later, caps)),
        an_act_is_within(pool, keep, act, books, limit, above, fits), O.second_of_both(sets, later, caps))
    case H.Free{} <> +rest 1n+ +n: a_history_is_within(pool, keep, often, limit, rest, books, n, above, fits, caps)
    case H.Free{} <> +rest 0n:
      a_history_is_within(pool, keep, often, limit, rest, H.lower(pool, keep, books), often,
        P.as_much(H.top(H.lower(pool, keep, books)), H.top(books), limit, a_lower_peak_keeps_the_ceiling(pool, keep, books),
          above), a_lower_peak_is_within(pool, keep, books, limit, fits), caps)

def H.a_heap_stays_under_the_most_its_ceiling_was(shape, limit, moves, ledger, under, fits, caps):
  match shape ledger:
    case H.Shape{+pool, +keep, +often} H.Ledger{+books, +left}:
      a_history_is_within(pool, keep, often, limit, moves, books, left, under, fits, caps)

# What goes back had to.

law a_number_is_itself:
  for +a: Nat
  {Nat.is_eq(a, a) == True{} : Bool}

def a_number_is_itself(a):
  match a:
    case 0n: {==}
    case 1n+n: a_number_is_itself(n)

law equal_means_the_same:
  for +a: Nat
  for +b: Nat
  for +equal: {Nat.is_eq(a, b) == True{} : Bool}
  {a == b : Nat}

def equal_means_the_same(a, b, equal):
  match a b:
    case 0n 0n: {==}
    case 0n 1n+m: Equal.cong(Bool, Nat, x => H.pick(x, 1n+m, 0n), False{}, True{}, equal)
    case 1n+n 0n: Equal.cong(Bool, Nat, x => H.pick(x, 0n, 1n+n), False{}, True{}, equal)
    case 1n+ +n 1n+ +m: Equal.cong(Nat, Nat, x => 1n+x, n, m, equal_means_the_same(n, m, equal))

law the_second_is_enough:
  for +a: Bool
  for +b: Bool
  for +yes: {b == True{} : Bool}
  {Bool.or(a, b) == True{} : Bool}

def the_second_is_enough(a, b, yes):
  match a:
    case True{}: {==}
    case False{}: yes

def gone(+pool: Nat, +keep: Nat, +bytes: Nat, +most: Nat, +high: Nat, +left: Nat) -> Bool:
  Bool.not(H.may_hold(H.with(pool, bytes, 1n+left), most, high, keep))

law the_last_to_go_had_to:
  for +equal: Bool
  for +pool: Nat
  for +keep: Nat
  for +bytes: Nat
  for +most: Nat
  for +high: Nat
  for +left: Nat
  for +count: Nat
  for +told: {Nat.is_eq(left, count) == equal : Bool}
  for +not_held: {gone(pool, keep, bytes, most, high, count) == True{} : Bool}
  for +before: {Bool.or(equal, gone(pool, keep, bytes, most, high, left)) == True{} : Bool}
  {gone(pool, keep, bytes, most, high, left) == True{} : Bool}

def the_last_to_go_had_to(equal, pool, keep, bytes, most, high, left, count, told, not_held, before):
  match equal:
    case False{}: before
    case True{}:
      Equal.trans(Bool, gone(pool, keep, bytes, most, high, left), gone(pool, keep, bytes, most, high, count), True{},
        Equal.cong(Nat, Bool, x => gone(pool, keep, bytes, most, high, x), left, count,
          equal_means_the_same(left, count, told)), not_held)

law one_step_of_giving_back:
  for +held: Bool
  for +pool: Nat
  for +keep: Nat
  for +bytes: Nat
  for +most: Nat
  for +high: Nat
  for +left: Nat
  for +count: Nat
  for +told: {H.may_hold(H.with(pool, bytes, 1n+count), most, high, keep) == held : Bool}
  for +before: {Bool.or(Nat.is_eq(left, count), gone(pool, keep, bytes, most, high, left)) == True{} : Bool}
  {Bool.or(Nat.is_eq(H.pick(held, 1n+count, left), 1n+count),
    gone(pool, keep, bytes, most, high, H.pick(held, 1n+count, left))) == True{} : Bool}

def one_step_of_giving_back(held, pool, keep, bytes, most, high, left, count, told, before):
  match held:
    case True{}:
      %Equal.sym(Bool, Nat.is_eq(count, count), True{}, a_number_is_itself(count)) : {
        Bool.or(_, gone(pool, keep, bytes, most, high, 1n+count)) == True{} : Bool}
      {==}
    case False{}:
      the_second_is_enough(Nat.is_eq(left, 1n+count), gone(pool, keep, bytes, most, high, left),
        the_last_to_go_had_to(Nat.is_eq(left, count), pool, keep, bytes, most, high, left, count, {==},
          Equal.cong(Bool, Bool, x => Bool.not(x), H.may_hold(H.with(pool, bytes, 1n+count), most, high, keep), False{},
            told), before))

def H.a_heap_gives_back_no_more_than_it_must(pool, keep, count, bytes, most, high):
  match count:
    case 0n: {==}
    case 1n+ +n:
      one_step_of_giving_back(H.may_hold(H.with(pool, bytes, 1n+n), most, high, keep), pool, keep, bytes, most, high,
        H.shed(pool, keep, n, bytes, most, high), n, {==},
        H.a_heap_gives_back_no_more_than_it_must(pool, keep, n, bytes, most, high))

def H.a_settled_heap_holds_no_more_than_it_uses_and_may_keep(pool, keep, books):
  match books:
    case H.Books{+bytes, +count, +most, _}:
      P.held_part(pool, keep, bytes, H.shed(pool, keep, count, bytes, most, bytes), most, bytes,
        P.shedding_is_right(pool, keep, count, bytes, most, bytes, O.same(bytes)))

def H.a_trimmed_heap_holds_what_it_uses(pool, books):
  match books:
    case H.Books{+bytes, _, _, _}: O.nothing_more(bytes)

def H.holding_is_the_bytes_in_use(pool, books):
  match books:
    case H.Books{+bytes, +count, _, _}:
      +rest = Nat.mul(count, pool)
      %O.sum_commutes(rest, bytes) : {Nat.sub(_, rest) == bytes : Nat}
      O.taking_back_what_was_added(rest, bytes)

# Use that stays low.

law less_one_pool:
  for +a: Nat
  for +pool: Nat
  for +rest: Nat
  for +fits: P.le(a, Nat.add(pool, rest))
  P.le(Nat.sub(a, pool), rest)

def less_one_pool(a, pool, rest, fits):
  match a pool:
    case 0n 0n: O.least(rest)
    case 0n 1n+_: O.least(rest)
    case 1n+n 0n: fits
    case 1n+n 1n+m: less_one_pool(n, m, rest, fits)

law the_peak_rises_only_to_what_is_in_use:
  for +pool: Nat
  for +keep: Nat
  for +act: H.Act
  for +books: H.Books
  P.le(H.peak(H.act_on(pool, keep, act, books)), Nat.max(H.peak(books), H.used(H.act_on(pool, keep, act, books))))

law a_taken_pool_raises_the_peak:
  for +room: Bool
  for +pool: Nat
  for +bytes: Nat
  for +most: Nat
  for +high: Nat
  P.le(H.peak(H.grow_if(room, pool, bytes, most, high)), Nat.max(high, H.used(H.grow_if(room, pool, bytes, most, high))))

def a_taken_pool_raises_the_peak(room, pool, bytes, most, high):
  match room:
    case True{}: O.same(Nat.max(high, Nat.add(bytes, pool)))
    case False{}: O.first_is_no_more_than_the_larger(high, bytes)

law a_given_pool_leaves_the_peak:
  for +under: Bool
  for +pool: Nat
  for +keep: Nat
  for +bytes: Nat
  for +count: Nat
  for +most: Nat
  for +high: Nat
  P.le(H.peak(H.shed_unless(under, pool, keep, bytes, count, most, high)),
    Nat.max(high, H.used(H.shed_unless(under, pool, keep, bytes, count, most, high))))

def a_given_pool_leaves_the_peak(under, pool, keep, bytes, count, most, high):
  match under:
    case True{}: O.first_is_no_more_than_the_larger(high, bytes)
    case False{}: O.first_is_no_more_than_the_larger(high, bytes)

law an_emptied_pool_leaves_the_peak:
  for +in_use: Bool
  for +pool: Nat
  for +keep: Nat
  for +bytes: Nat
  for +count: Nat
  for +most: Nat
  for +high: Nat
  P.le(H.peak(H.empty_if(in_use, pool, keep, bytes, count, most, high)),
    Nat.max(high, H.used(H.empty_if(in_use, pool, keep, bytes, count, most, high))))

def an_emptied_pool_leaves_the_peak(in_use, pool, keep, bytes, count, most, high):
  match in_use:
    case False{}: O.first_is_no_more_than_the_larger(high, bytes)
    case True{}:
      +less = Nat.sub(bytes, pool)
      a_given_pool_leaves_the_peak(Nat.is_le(H.with(pool, less, 1n+count), most), pool, keep, less, 1n+count, most, high)

law a_rise_or_none_raises_the_peak:
  for +room: Bool
  for +risen: H.Books
  for +books: H.Books
  for +high: Nat
  for +one: P.le(H.peak(risen), Nat.max(high, H.used(risen)))
  for +two: P.le(H.peak(books), Nat.max(high, H.used(books)))
  P.le(H.peak(H.unless_refused(room, risen, books)), Nat.max(high, H.used(H.unless_refused(room, risen, books))))

def a_rise_or_none_raises_the_peak(room, risen, books, high, one, two):
  match room:
    case True{}: one
    case False{}: two

law a_rise_raises_the_peak:
  for +room: Bool
  for +pool: Nat
  for +keep: Nat
  for +more: Nat
  for +bytes: Nat
  for +count: Nat
  for +most: Nat
  for +high: Nat
  P.le(H.peak(H.rise_if(room, pool, keep, more, bytes, count, most, high)),
    Nat.max(high, H.used(H.rise_if(room, pool, keep, more, bytes, count, most, high))))

def a_rise_raises_the_peak(room, pool, keep, more, bytes, count, most, high):
  match room:
    case True{}: O.same(Nat.max(high, Nat.add(bytes, more)))
    case False{}: O.first_is_no_more_than_the_larger(high, bytes)

def the_peak_rises_only_to_what_is_in_use(pool, keep, act, books):
  match act books:
    case H.Open{} H.Books{+bytes, 0n, _, +high}: O.first_is_no_more_than_the_larger(high, bytes)
    case H.Open{} H.Books{+bytes, 1n+_, _, +high}: O.same(Nat.max(high, Nat.add(bytes, pool)))
    case H.Grow{} H.Books{+bytes, 1n+_, _, +high}: O.same(Nat.max(high, Nat.add(bytes, pool)))
    case H.Grow{} H.Books{+bytes, 0n, +most, +high}:
      a_taken_pool_raises_the_peak(Nat.is_le(pool, Nat.sub(most, bytes)), pool, bytes, most, high)
    case H.Empty{} H.Books{+bytes, +count, +most, +high}:
      an_emptied_pool_leaves_the_peak(Nat.is_le(pool, bytes), pool, keep, bytes, count, most, high)
    case H.Rise{+more} H.Books{+bytes, +count, +most, +high}:
      +left = H.room_for(pool, count, bytes, most, more)
      +room = Nat.is_le(more, Nat.sub(most, H.with(pool, bytes, left)))
      a_rise_or_none_raises_the_peak(room, H.rise_if(room, pool, keep, more, bytes, left, most, high),
        H.Books{bytes, count, most, high}, high,
        a_rise_raises_the_peak(room, pool, keep, more, bytes, left, most, high),
        O.first_is_no_more_than_the_larger(high, bytes))
    case H.Fall{+less} H.Books{+bytes, _, _, +high}: O.first_is_no_more_than_the_larger(high, Nat.sub(bytes, less))
    case H.Settle{} H.Books{+bytes, _, _, +high}: O.second_is_no_more_than_the_larger(high, bytes)
    case H.Trim{} H.Books{+bytes, _, _, +high}: O.second_is_no_more_than_the_larger(high, bytes)
    case H.Cap{_} H.Books{+bytes, _, _, +high}: O.first_is_no_more_than_the_larger(high, bytes)

def goal(+level: Nat, +pool: Nat, +often: Nat, +count: Nat, +left: Nat) -> Nat:
  Nat.add(level, Nat.mul(H.falls(often, count, left), pool))

law a_lower_peak_is_nearer:
  for +pool: Nat
  for +keep: Nat
  for +books: H.Books
  for +level: Nat
  for +rest: Nat
  for +low: P.le(H.used(H.lower(pool, keep, books)), level)
  for +enough: P.le(H.peak(books), Nat.add(level, Nat.add(pool, rest)))
  P.le(H.peak(H.lower(pool, keep, books)), Nat.add(level, rest))

def a_lower_peak_is_nearer(pool, keep, books, level, rest, low, enough):
  match books:
    case H.Books{+bytes, _, _, +high}:
      O.the_larger_is_no_more_than_a_limit(Nat.sub(high, pool), bytes, Nat.add(level, rest),
        less_one_pool(high, pool, Nat.add(level, rest),
          P.as_much(high, high, Nat.add(pool, Nat.add(level, rest)), {==},
            O.onward(high, Nat.add(level, Nat.add(pool, rest)), Nat.add(pool, Nat.add(level, rest)), enough,
              P.as_much(Nat.add(level, Nat.add(pool, rest)), Nat.add(pool, Nat.add(level, rest)),
                Nat.add(pool, Nat.add(level, rest)), O.sum_swaps(level, pool, rest),
                O.same(Nat.add(pool, Nat.add(level, rest))))))),
        O.onward(bytes, level, Nat.add(level, rest), low, O.more_is_more(level, rest)))

law low_use_ends_low:
  for +pool: Nat
  for +keep: Nat
  for +often: Nat
  for +level: Nat
  for +moves: List<&2, H.Move>
  for +books: H.Books
  for +left: Nat
  for +before: {P.sound(pool, keep, books) == True{} : Bool}
  for +low: {H.stays_low(H.Shape{pool, keep, often}, level, moves, H.Ledger{books, left}) == True{} : Bool}
  for +enough: P.le(H.peak(books), goal(level, pool, often, H.frees(moves), left))
  P.le(H.held(pool, H.books_of(H.run(H.Shape{pool, keep, often}, moves, H.Ledger{books, left}))), Nat.add(level, keep))

def low_use_ends_low(pool, keep, often, level, moves, books, left, before, low, enough):
  match moves left:
    case Nil{} +n:
      O.onward(H.held(pool, books), Nat.add(H.peak(books), keep), Nat.add(level, keep),
        P.books_held(pool, keep, books, before),
        O.both_grow(H.peak(books), keep, level, keep,
          O.onward(H.peak(books), Nat.add(level, 0n), level, enough,
            P.as_much(Nat.add(level, 0n), level, level, O.nothing_more(level), O.same(level))), O.same(keep)))
    case H.Do{+act} <> +rest +n:
      +next = H.act_on(pool, keep, act, books)
      +now = Nat.is_le(H.used(next), level)
      +later = H.stays_low(H.Shape{pool, keep, often}, level, rest, H.Ledger{next, n})
      +limit = goal(level, pool, often, H.frees(rest), n)
      low_use_ends_low(pool, keep, often, level, rest, next, n, P.an_act_is_right(pool, keep, act, books, before),
        O.second_of_both(now, later, low),
        O.onward(H.peak(next), Nat.max(H.peak(books), H.used(next)), limit,
          the_peak_rises_only_to_what_is_in_use(pool, keep, act, books),
          O.the_larger_is_no_more_than_a_limit(H.peak(books), H.used(next), limit, enough,
            O.onward(H.used(next), level, limit, O.first_of_both(now, later, low),
              O.more_is_more(level, Nat.mul(H.falls(often, H.frees(rest), n), pool))))))
    case H.Free{} <> +rest 1n+ +n:
      +now = Nat.is_le(H.used(books), level)
      +later = H.stays_low(H.Shape{pool, keep, often}, level, rest, H.Ledger{books, n})
      low_use_ends_low(pool, keep, often, level, rest, books, n, before, O.second_of_both(now, later, low), enough)
    case H.Free{} <> +rest 0n:
      +next = H.lower(pool, keep, books)
      +now = Nat.is_le(H.used(next), level)
      +later = H.stays_low(H.Shape{pool, keep, often}, level, rest, H.Ledger{next, often})
      low_use_ends_low(pool, keep, often, level, rest, next, often, P.a_lower_peak_is_right(pool, keep, books),
        O.second_of_both(now, later, low),
        a_lower_peak_is_nearer(pool, keep, books, level, Nat.mul(H.falls(often, H.frees(rest), often), pool),
          O.first_of_both(now, later, low), enough))

law low_use_from_a_ledger:
  for +pool: Nat
  for +keep: Nat
  for +often: Nat
  for +level: Nat
  for +moves: List<&2, H.Move>
  for +ledger: H.Ledger
  for +before: {P.sound(pool, keep, H.books_of(ledger)) == True{} : Bool}
  for +low: {H.stays_low(H.Shape{pool, keep, often}, level, moves, ledger) == True{} : Bool}
  for +enough: P.le(H.peak(H.books_of(ledger)), goal(level, pool, often, H.frees(moves), H.left_of(ledger)))
  P.le(H.held(pool, H.books_of(H.run(H.Shape{pool, keep, often}, moves, ledger))), Nat.add(level, keep))

def low_use_from_a_ledger(pool, keep, often, level, moves, ledger, before, low, enough):
  match ledger:
    case H.Ledger{+books, +left}: low_use_ends_low(pool, keep, often, level, moves, books, left, before, low, enough)

def H.use_that_stays_low_gives_the_pools_back(shape, most, earlier, level, moves, low, enough):
  match shape:
    case H.Shape{+pool, +keep, +often}:
      low_use_from_a_ledger(pool, keep, often, level, moves,
        H.run(H.Shape{pool, keep, often}, earlier, H.start(H.Shape{pool, keep, often}, most)),
        P.every_history_is_right(pool, keep, often, most, earlier), low, enough)

law the_frees_left_run_out:
  for +often: Nat
  for +left: Nat
  for +count: Nat
  {H.falls(often, Nat.add(1n+left, count), left) == 1n+H.falls(often, count, often) : Nat}

def the_frees_left_run_out(often, left, count):
  match left:
    case 0n: {==}
    case 1n+ +n: the_frees_left_run_out(often, n, count)

law every_round_is_a_fall:
  for +often: Nat
  for +count: Nat
  {H.falls(often, H.times(count, often), often) == count : Nat}

def every_round_is_a_fall(often, count):
  match count:
    case 0n: {==}
    case 1n+ +n:
      Equal.trans(Nat, H.falls(often, Nat.add(1n+often, H.times(n, often)), often),
        1n+H.falls(often, H.times(n, often), often), 1n+n, the_frees_left_run_out(often, often, H.times(n, often)),
        Equal.cong(Nat, Nat, x => 1n+x, H.falls(often, H.times(n, often), often), n, every_round_is_a_fall(often, n)))

def H.the_peak_falls_once_in_so_many_frees(often, left, count):
  Equal.trans(Nat, H.falls(often, Nat.add(1n+left, H.times(count, often)), left),
    1n+H.falls(often, H.times(count, often), often), 1n+count,
    the_frees_left_run_out(often, left, H.times(count, often)),
    Equal.cong(Nat, Nat, x => 1n+x, H.falls(often, H.times(count, often), often), count,
      every_round_is_a_fall(often, count)))

def H.a_heap_can_reach_each_condition(): {==}

def H.the_numbers_the_heap_has_are_in_range(): {==}
