import Base
import ./LAWS.bend as L
import ./COST.bend as C
import ./ORDER.bend as O

law a_larger_size_has_no_lower_class:
  for +bytes: Nat
  for +extra: Nat
  for +less: Nat
  for +left: Nat
  {Nat.is_le(L.class_from(bytes, less, left), L.class_from(Nat.add(bytes, extra), less, left)) == True{} : Bool}

def a_larger_size_has_no_lower_class(bytes, extra, less, left):
  match bytes left:
    case 0n +l: O.least(L.class_from(extra, less, l))
    case 1n+b 0n: a_larger_size_has_no_lower_class(b, extra, less, less)
    case 1n+b 1n+l: a_larger_size_has_no_lower_class(b, extra, less, l)

def widths(+bytes: Nat, +less: Nat, +left: Nat) -> Nat:
  Nat.mul(L.class_from(bytes, less, left), 1n+less)

law widths_hold_the_bytes:
  for +bytes: Nat
  for +left: Nat
  for +less: Nat
  {Nat.is_le(bytes, Nat.add(widths(bytes, less, left), left)) == True{} : Bool}

def widths_hold_the_bytes(bytes, left, less):
  match bytes left:
    case 0n +l: O.least(Nat.add(widths(0n, less, l), l))
    case 1n+b 0n:
      +rest = widths(b, less, less)
      %Equal.sym(Nat, Nat.add(Nat.add(less, rest), 0n), Nat.add(less, rest), O.nothing_more(Nat.add(less, rest))) : {
        Nat.is_le(b, _) == True{} : Bool}
      %O.sum_commutes(rest, less) : {Nat.is_le(b, _) == True{} : Bool}
      widths_hold_the_bytes(b, less, less)
    case 1n+b 1n+l:
      %Equal.sym(Nat, Nat.add(widths(b, less, l), 1n+l), 1n+Nat.add(widths(b, less, l), l),
        O.add_after(widths(b, less, l), l)) : {Nat.is_le(1n+b, _) == True{} : Bool}
      widths_hold_the_bytes(b, l, less)

def C.rounding_up_loses_nothing(less, bytes):
  %O.nothing_more(C.round_up(bytes, less)) : {Nat.is_le(bytes, _) == True{} : Bool}
  widths_hold_the_bytes(bytes, 0n, less)

law widths_add_less_than_one:
  for +bytes: Nat
  for +left: Nat
  for +less: Nat
  for +inside: {Nat.is_le(left, less) == True{} : Bool}
  {Nat.is_le(Nat.add(widths(bytes, less, left), left), Nat.add(bytes, less)) == True{} : Bool}

def widths_add_less_than_one(bytes, left, less, inside):
  match bytes left:
    case 0n _: inside
    case 1n+b 0n:
      +rest = widths(b, less, less)
      %Equal.sym(Nat, Nat.add(Nat.add(less, rest), 0n), Nat.add(less, rest), O.nothing_more(Nat.add(less, rest))) : {
        Nat.is_le(_, Nat.add(b, less)) == True{} : Bool}
      %O.sum_commutes(rest, less) : {Nat.is_le(_, Nat.add(b, less)) == True{} : Bool}
      widths_add_less_than_one(b, less, less, O.same(less))
    case 1n+b 1n+l:
      %Equal.sym(Nat, Nat.add(widths(b, less, l), 1n+l), 1n+Nat.add(widths(b, less, l), l),
        O.add_after(widths(b, less, l), l)) : {Nat.is_le(_, 1n+Nat.add(b, less)) == True{} : Bool}
      widths_add_less_than_one(b, l, less, O.onward(l, 1n+l, less, O.one_more(l), inside))

def C.rounding_up_adds_less_than_one_width(less, bytes):
  %O.nothing_more(C.round_up(bytes, less)) : {Nat.is_le(_, Nat.add(bytes, less)) == True{} : Bool}
  widths_add_less_than_one(bytes, 0n, less, O.least(less))

law a_size_holds_the_bytes:
  for +bytes: Nat
  for +grain: Nat
  {Nat.is_le(bytes, C.size(bytes, grain)) == True{} : Bool}

def a_size_holds_the_bytes(bytes, grain):
  O.onward(bytes, C.round_up(bytes, grain), C.size(bytes, grain), C.rounding_up_loses_nothing(grain, bytes),
    O.second_is_no_more_than_the_larger(1n+grain, C.round_up(bytes, grain)))

law a_pool_holds_the_block:
  for +block: Nat
  for +lead: Nat
  for +page: Nat
  for +least_pool: Nat
  {Nat.is_le(block, Nat.max(least_pool, C.round_up(Nat.add(lead, block), page))) == True{} : Bool}

def a_pool_holds_the_block(block, lead, page, least_pool):
  +pool = C.round_up(Nat.add(lead, block), page)
  O.onward(block, Nat.add(lead, block), Nat.max(least_pool, pool), O.more_before(lead, block),
    O.onward(Nat.add(lead, block), pool, Nat.max(least_pool, pool),
      C.rounding_up_loses_nothing(page, Nat.add(lead, block)), O.second_is_no_more_than_the_larger(least_pool, pool)))

law a_cost_holds_the_size:
  for +small: Bool
  for +size: Nat
  for +header: Nat
  for +lead: Nat
  for +page: Nat
  for +least_pool: Nat
  {Nat.is_le(size, C.cost_as(small, size, header, lead, page, least_pool)) == True{} : Bool}

def a_cost_holds_the_size(small, size, header, lead, page, least_pool):
  match small:
    case True{}: O.more_is_more(size, header)
    case False{}:
      O.onward(size, Nat.add(size, header), Nat.max(least_pool, C.round_up(Nat.add(lead, Nat.add(size, header)), page)),
        O.more_is_more(size, header), a_pool_holds_the_block(Nat.add(size, header), lead, page, least_pool))

def C.a_block_costs_no_less_than_its_bytes(layout, bytes):
  +size = C.size(bytes, C.grain_of(layout))
  O.onward(bytes, size, C.cost(layout, bytes), a_size_holds_the_bytes(bytes, C.grain_of(layout)),
    a_cost_holds_the_size(C.is_small(layout, bytes), size, C.header_of(layout), C.lead_of(layout), C.page_of(layout),
      C.pool_of(layout)))

law a_larger_size_rounds_no_lower:
  for +less: Nat
  for +small: Nat
  for +large: Nat
  for +grows: {Nat.is_le(small, large) == True{} : Bool}
  {Nat.is_le(C.round_up(small, less), C.round_up(large, less)) == True{} : Bool}

def a_larger_size_rounds_no_lower(less, small, large, grows):
  O.widths_grow(L.class_from(small, less, 0n), L.class_from(large, less, 0n), 1n+less,
    Equal.trans(Bool, Nat.is_le(L.class_from(small, less, 0n), L.class_from(large, less, 0n)),
      Nat.is_le(L.class_from(small, less, 0n), L.class_from(Nat.add(small, Nat.sub(large, small)), less, 0n)), True{},
      Equal.cong(Nat, Bool, x => Nat.is_le(L.class_from(small, less, 0n), L.class_from(x, less, 0n)), large,
        Nat.add(small, Nat.sub(large, small)),
        Equal.sym(Nat, Nat.add(small, Nat.sub(large, small)), large,
          Equal.trans(Nat, Nat.add(small, Nat.sub(large, small)), Nat.add(Nat.sub(large, small), small), large,
            O.sum_commutes(small, Nat.sub(large, small)), O.room_and_part(small, large, grows)))),
      a_larger_size_has_no_lower_class(small, Nat.sub(large, small), less, 0n)))

law a_larger_request_has_no_smaller_size:
  for +grain: Nat
  for +bytes: Nat
  for +extra: Nat
  {Nat.is_le(C.size(bytes, grain), C.size(Nat.add(bytes, extra), grain)) == True{} : Bool}

def a_larger_request_has_no_smaller_size(grain, bytes, extra):
  +now = C.round_up(bytes, grain)
  +then = C.round_up(Nat.add(bytes, extra), grain)
  O.the_larger_is_no_more_than_a_limit(1n+grain, now, Nat.max(1n+grain, then),
    O.first_is_no_more_than_the_larger(1n+grain, then),
    O.onward(now, then, Nat.max(1n+grain, then),
      a_larger_size_rounds_no_lower(grain, bytes, Nat.add(bytes, extra), O.more_is_more(bytes, extra)),
      O.second_is_no_more_than_the_larger(1n+grain, then)))

law true_is_not_false:
  for +a: Bool
  for +b: Bool
  for +holds: Bool
  for +yes: {holds == True{} : Bool}
  for +no: {holds == False{} : Bool}
  {a == b : Bool}

def true_is_not_false(a, b, holds, yes, no):
  O.not_both(a, b, Equal.trans(Bool, False{}, holds, True{}, Equal.sym(Bool, holds, False{}, no), yes))

law a_larger_size_costs_no_less:
  for +small: Bool
  for +still: Bool
  for +size: Nat
  for +larger: Nat
  for +header: Nat
  for +lead: Nat
  for +page: Nat
  for +least_pool: Nat
  for +sought: Nat
  for +farther: Nat
  for +most: Nat
  for +was: {Nat.is_le(sought, most) == small : Bool}
  for +holds: {Nat.is_le(farther, most) == still : Bool}
  for +grows: {Nat.is_le(size, larger) == True{} : Bool}
  for +wider: {Nat.is_le(sought, farther) == True{} : Bool}
  {Nat.is_le(C.cost_as(small, size, header, lead, page, least_pool),
    C.cost_as(still, larger, header, lead, page, least_pool)) == True{} : Bool}

def a_larger_size_costs_no_less(small, still, size, larger, header, lead, page, least_pool, sought, farther, most, was,
  holds, grows, wider):
  match small still:
    case True{} True{}: O.both_grow(size, header, larger, header, grows, O.same(header))
    case True{} False{}:
      O.onward(Nat.add(size, header), Nat.add(larger, header),
        Nat.max(least_pool, C.round_up(Nat.add(lead, Nat.add(larger, header)), page)),
        O.both_grow(size, header, larger, header, grows, O.same(header)),
        a_pool_holds_the_block(Nat.add(larger, header), lead, page, least_pool))
    case False{} True{}:
      true_is_not_false(Nat.is_le(C.cost_as(False{}, size, header, lead, page, least_pool), Nat.add(larger, header)),
        True{}, Nat.is_le(sought, most), O.onward(sought, farther, most, wider, holds), was)
    case False{} False{}:
      +now = C.round_up(Nat.add(lead, Nat.add(size, header)), page)
      +then = C.round_up(Nat.add(lead, Nat.add(larger, header)), page)
      O.the_larger_is_no_more_than_a_limit(least_pool, now, Nat.max(least_pool, then),
        O.first_is_no_more_than_the_larger(least_pool, then),
        O.onward(now, then, Nat.max(least_pool, then),
          a_larger_size_rounds_no_lower(page, Nat.add(lead, Nat.add(size, header)), Nat.add(lead, Nat.add(larger, header)),
            O.both_grow(lead, Nat.add(size, header), lead, Nat.add(larger, header), O.same(lead),
              O.both_grow(size, header, larger, header, grows, O.same(header)))),
          O.second_is_no_more_than_the_larger(least_pool, then)))

law ranks_grow:
  for +a: Nat
  for +b: Nat
  for +less: Nat
  for +left: Nat
  for +more: Nat
  for +per: Nat
  for +grows: {Nat.is_le(a, b) == True{} : Bool}
  {Nat.is_le(C.rank_from(a, less, left, more, per), C.rank_from(b, less, left, more, per)) == True{} : Bool}

def ranks_grow(a, b, less, left, more, per, grows):
  match a b left more:
    case 0n +y +l +m: O.least(C.rank_from(y, less, l, m, per))
    case 1n+x 0n +l +m:
      O.not_both(Nat.is_le(C.rank_from(1n+x, less, l, m, per), C.rank_from(0n, less, l, m, per)), True{}, grows)
    case 1n+x 1n+y 1n+l +m: ranks_grow(x, y, less, l, m, per, grows)
    case 1n+x 1n+y 0n 1n+m: ranks_grow(x, y, less, less, m, per, grows)
    case 1n+x 1n+y 0n 0n:
      ranks_grow(x, y, 1n+Nat.add(less, less), 1n+Nat.add(less, less), per, per, grows)

law a_width_is_no_less_than_the_first:
  for +bytes: Nat
  for +less: Nat
  for +left: Nat
  for +more: Nat
  for +per: Nat
  {Nat.is_le(less, C.width_from(bytes, less, left, more, per)) == True{} : Bool}

def a_width_is_no_less_than_the_first(bytes, less, left, more, per):
  match bytes left more:
    case 0n _ _: O.same(less)
    case 1n+b 1n+l +m: a_width_is_no_less_than_the_first(b, less, l, m, per)
    case 1n+b 0n 1n+m: a_width_is_no_less_than_the_first(b, less, less, m, per)
    case 1n+b 0n 0n:
      +twice : Nat = 1n+Nat.add(less, less)
      O.onward(less, twice, C.width_from(b, twice, twice, per, per), O.more_before(1n+less, less),
        a_width_is_no_less_than_the_first(b, twice, twice, per, per))

law widths_of_classes_grow:
  for +a: Nat
  for +b: Nat
  for +less: Nat
  for +left: Nat
  for +more: Nat
  for +per: Nat
  for +grows: {Nat.is_le(a, b) == True{} : Bool}
  {Nat.is_le(C.width_from(a, less, left, more, per), C.width_from(b, less, left, more, per)) == True{} : Bool}

def widths_of_classes_grow(a, b, less, left, more, per, grows):
  match a b left more:
    case 0n +y +l +m: a_width_is_no_less_than_the_first(y, less, l, m, per)
    case 1n+x 0n +l +m:
      O.not_both(Nat.is_le(C.width_from(1n+x, less, l, m, per), C.width_from(0n, less, l, m, per)), True{}, grows)
    case 1n+x 1n+y 1n+l +m: widths_of_classes_grow(x, y, less, l, m, per, grows)
    case 1n+x 1n+y 0n 1n+m: widths_of_classes_grow(x, y, less, less, m, per, grows)
    case 1n+x 1n+y 0n 0n:
      widths_of_classes_grow(x, y, 1n+Nat.add(less, less), 1n+Nat.add(less, less), per, per, grows)

law either_search_grows:
  for +one: Bool
  for +two: Bool
  for +a: Nat
  for +b: Nat
  for +width: Nat
  for +wider: Nat
  for +linear: Nat
  for +was: {Nat.is_le(1n+a, linear) == one : Bool}
  for +now: {Nat.is_le(1n+b, linear) == two : Bool}
  for +grows: {Nat.is_le(a, b) == True{} : Bool}
  for +widens: {Nat.is_le(width, wider) == True{} : Bool}
  {Nat.is_le(C.search_as(one, a, width), C.search_as(two, b, wider)) == True{} : Bool}

def either_search_grows(one, two, a, b, width, wider, linear, was, now, grows, widens):
  match one two:
    case True{} True{}: grows
    case True{} False{}: O.onward(a, b, Nat.add(b, wider), grows, O.more_is_more(b, wider))
    case False{} True{}:
      true_is_not_false(Nat.is_le(Nat.add(a, width), b), True{}, Nat.is_le(1n+a, linear),
        O.onward(1n+a, 1n+b, linear, grows, now), was)
    case False{} False{}: O.both_grow(a, width, b, wider, grows, widens)

law searches_grow:
  for +classes: C.Classes
  for +a: Nat
  for +b: Nat
  for +grows: {Nat.is_le(a, b) == True{} : Bool}
  {Nat.is_le(C.search(classes, a), C.search(classes, b)) == True{} : Bool}

def searches_grow(classes, a, b, grows):
  match classes:
    case C.Classes{+less, +per, +linear}:
      +more : Nat = 1n+Nat.add(per, per)
      either_search_grows(Nat.is_le(1n+a, linear), Nat.is_le(1n+b, linear), a, b,
        C.width_from(a, less, less, more, per), C.width_from(b, less, less, more, per), linear, {==}, {==}, grows,
        widths_of_classes_grow(a, b, less, less, more, per, grows))

law either_search_holds_the_size:
  for +as_it_is: Bool
  for +size: Nat
  for +width: Nat
  {Nat.is_le(size, C.search_as(as_it_is, size, width)) == True{} : Bool}

def either_search_holds_the_size(as_it_is, size, width):
  match as_it_is:
    case True{}: O.same(size)
    case False{}: O.more_is_more(size, width)

law a_search_holds_the_size:
  for +classes: C.Classes
  for +size: Nat
  {Nat.is_le(size, C.search(classes, size)) == True{} : Bool}

def a_search_holds_the_size(classes, size):
  match classes:
    case C.Classes{+less, +per, +linear}:
      either_search_holds_the_size(Nat.is_le(1n+size, linear), size,
        C.width_from(size, less, less, 1n+Nat.add(per, per), per))

law a_larger_block_ranks_no_lower:
  for +classes: C.Classes
  for +a: Nat
  for +b: Nat
  for +grows: {Nat.is_le(a, b) == True{} : Bool}
  {Nat.is_le(C.rank(classes, a), C.rank(classes, b)) == True{} : Bool}

def a_larger_block_ranks_no_lower(classes, a, b, grows):
  match classes:
    case C.Classes{+less, +per, +linear}: ranks_grow(a, b, less, less, 1n+Nat.add(per, per), per, grows)

law a_larger_request_searches_no_lower:
  for +layout: C.Layout
  for +bytes: Nat
  for +extra: Nat
  {Nat.is_le(C.search_of(layout, bytes), C.search_of(layout, Nat.add(bytes, extra))) == True{} : Bool}

def a_larger_request_searches_no_lower(layout, bytes, extra):
  +grain = C.grain_of(layout)
  searches_grow(C.classes_of(layout), C.size(bytes, grain), C.size(Nat.add(bytes, extra), grain),
    a_larger_request_has_no_smaller_size(grain, bytes, extra))

def C.a_larger_request_costs_no_less(layout, bytes, extra):
  +grain = C.grain_of(layout)
  +more = Nat.add(bytes, extra)
  a_larger_size_costs_no_less(C.is_small(layout, bytes), C.is_small(layout, more), C.size(bytes, grain),
    C.size(more, grain), C.header_of(layout), C.lead_of(layout), C.page_of(layout), C.pool_of(layout),
    C.search_of(layout, bytes), C.search_of(layout, more), C.largest_of(layout), {==}, {==},
    a_larger_request_has_no_smaller_size(grain, bytes, extra), a_larger_request_searches_no_lower(layout, bytes, extra))

law both_are_true:
  for +a: Bool
  for +b: Bool
  for +one: {a == True{} : Bool}
  for +two: {b == True{} : Bool}
  {Bool.and(a, b) == True{} : Bool}

def both_are_true(a, b, one, two):
  match a:
    case True{}: two
    case False{}: one

def C.a_free_block_within_reach_is_always_found(layout, bytes, left, reaches):
  +header = C.header_of(layout)
  +search = C.search_of(layout, bytes)
  +classes = C.classes_of(layout)
  both_are_true(Nat.is_le(header, left), Nat.is_le(C.rank(classes, search), C.rank(classes, Nat.sub(left, header))),
    O.onward(header, Nat.add(header, search), left, O.more_is_more(header, search), reaches),
    a_larger_block_ranks_no_lower(classes, search, Nat.sub(left, header), O.the_rest_fits(header, search, left, reaches)))

def C.a_small_block_reaches_no_less_than_its_cost(layout, bytes, small):
  +size = C.size(bytes, C.grain_of(layout))
  +header = C.header_of(layout)
  +search = C.search_of(layout, bytes)
  %Equal.sym(Bool, C.is_small(layout, bytes), True{}, small) : {
    Nat.is_le(C.cost_as(_, size, header, C.lead_of(layout), C.page_of(layout), C.pool_of(layout)),
      C.reach(layout, bytes)) == True{} : Bool}
  %O.sum_commutes(search, header) : {Nat.is_le(Nat.add(size, header), _) == True{} : Bool}
  O.both_grow(size, header, search, header, a_search_holds_the_size(C.classes_of(layout), size), O.same(header))

def C.each_kind_of_block_has_a_cost(): {==}

def C.a_block_that_fits_can_be_passed_over(): {==}

# A block that finds no pool takes a new one, so no block takes more than this.
def most_taken(small: Bool, pool: Nat, bytes: Nat) -> Nat:
  match small:
    case True{}: pool
    case False{}: bytes

def most_for(+layout: C.Layout, +bytes: Nat) -> Nat:
  most_taken(C.is_small(layout, bytes), C.pool_of(layout), C.cost(layout, bytes))

def most_of(blocks: List<&2, Nat>, +layout: C.Layout) -> Nat:
  match blocks:
    case Nil{}: 0n
    case +bytes <> rest: Nat.add(most_for(layout, bytes), most_of(rest, layout))

def reach_of(blocks: List<&2, Nat>, +layout: C.Layout) -> Nat:
  match blocks:
    case Nil{}: 0n
    case +bytes <> rest: Nat.add(C.reach(layout, bytes), reach_of(rest, layout))

law one_block_takes_no_more:
  for +small: Bool
  for +fit: C.Fit
  for +pool: Nat
  for +bytes: Nat
  {Nat.is_le(C.takes(small, fit, pool, bytes), most_taken(small, pool, bytes)) == True{} : Bool}

def one_block_takes_no_more(small, fit, pool, bytes):
  match small fit:
    case False{} _: O.same(bytes)
    case True{} C.Full{}: O.same(pool)
    case True{} C.Fits{_}: O.least(pool)

law blocks_take_no_more:
  for +blocks: List<&2, Nat>
  for +rooms: List<&2, Nat>
  for +layout: C.Layout
  {Nat.is_le(C.place(blocks, rooms, layout), most_of(blocks, layout)) == True{} : Bool}

def blocks_take_no_more(blocks, rooms, layout):
  match blocks:
    case Nil{}: {==}
    case +bytes <> +rest:
      +small = C.is_small(layout, bytes)
      +fit = C.fit_in(rooms, layout, bytes)
      +pool = C.pool_of(layout)
      +cost = C.cost(layout, bytes)
      +left = C.rooms_left(small, fit, rooms, C.room_of(layout), cost)
      O.both_grow(C.takes(small, fit, pool, cost), C.place(rest, left, layout), most_taken(small, pool, cost),
        most_of(rest, layout), one_block_takes_no_more(small, fit, pool, cost), blocks_take_no_more(rest, left, layout))

def sum(blocks: List<&2, Nat>) -> Nat:
  match blocks:
    case Nil{}: 0n
    case bytes <> rest: Nat.add(bytes, sum(rest))

law any_order_adds_up:
  for +order: C.Order
  for +each: Nat
  for +head: Nat
  {sum(C.blocks(order, each, head)) == Nat.add(Nat.add(each, each), head) : Nat}

def any_order_adds_up(order, each, head):
  match order:
    case C.HeadFirst{}:
      %O.nothing_more(each) : {Nat.add(head, Nat.add(each, Nat.add(each, 0n))) == Nat.add(Nat.add(each, _), head) : Nat}
      O.sum_commutes(head, Nat.add(each, Nat.add(each, 0n)))
    case C.HeadBetween{}:
      %Equal.sym(Nat, Nat.add(each, 0n), each, O.nothing_more(each)) : {
        Nat.add(each, Nat.add(head, _)) == Nat.add(Nat.add(each, each), head) : Nat}
      %Equal.sym(Nat, Nat.add(Nat.add(each, each), head), Nat.add(each, Nat.add(each, head)),
        O.sum_associates(each, each, head)) : {Nat.add(each, Nat.add(head, each)) == _ : Nat}
      Equal.cong(Nat, Nat, x => Nat.add(each, x), Nat.add(head, each), Nat.add(each, head), O.sum_commutes(head, each))
    case C.HeadLast{}:
      %Equal.sym(Nat, Nat.add(head, 0n), head, O.nothing_more(head)) : {
        Nat.add(each, Nat.add(each, _)) == Nat.add(Nat.add(each, each), head) : Nat}
      Equal.sym(Nat, Nat.add(Nat.add(each, each), head), Nat.add(each, Nat.add(each, head)),
        O.sum_associates(each, each, head))

law any_order_sums_the_most:
  for +order: C.Order
  for +layout: C.Layout
  for +frame: Nat
  for +head: Nat
  {most_of(C.blocks(order, frame, head), layout) ==
    sum(C.blocks(order, most_for(layout, frame), most_for(layout, head))) : Nat}

def any_order_sums_the_most(order, layout, frame, head):
  match order:
    case C.HeadFirst{}: {==}
    case C.HeadBetween{}: {==}
    case C.HeadLast{}: {==}

law any_order_sums_the_reach:
  for +order: C.Order
  for +layout: C.Layout
  for +frame: Nat
  for +head: Nat
  {reach_of(C.blocks(order, frame, head), layout) ==
    sum(C.blocks(order, C.reach(layout, frame), C.reach(layout, head))) : Nat}

def any_order_sums_the_reach(order, layout, frame, head):
  match order:
    case C.HeadFirst{}: {==}
    case C.HeadBetween{}: {==}
    case C.HeadLast{}: {==}

law any_order_takes_no_more:
  for +order: C.Order
  for +layout: C.Layout
  for +frame: Nat
  for +head: Nat
  {Nat.is_le(C.place(C.blocks(order, frame, head), Nil{}, layout),
    Nat.add(Nat.add(most_for(layout, frame), most_for(layout, frame)), most_for(layout, head))) == True{} : Bool}

def any_order_takes_no_more(order, layout, frame, head):
  +taken = C.place(C.blocks(order, frame, head), Nil{}, layout)
  %any_order_adds_up(order, most_for(layout, frame), most_for(layout, head)) : {Nat.is_le(taken, _) == True{} : Bool}
  %any_order_sums_the_most(order, layout, frame, head) : {Nat.is_le(taken, _) == True{} : Bool}
  blocks_take_no_more(C.blocks(order, frame, head), Nil{}, layout)

law the_most_is_within:
  for +small: Bool
  for +pool: Nat
  for +bytes: Nat
  for +limit: Nat
  for +one: {Nat.is_le(pool, limit) == True{} : Bool}
  for +two: {Nat.is_le(bytes, limit) == True{} : Bool}
  {Nat.is_le(most_taken(small, pool, bytes), limit) == True{} : Bool}

def the_most_is_within(small, pool, bytes, limit, one, two):
  match small:
    case True{}: one
    case False{}: two

law what_follows_fits:
  for +start: Nat
  for +a: Nat
  for +b: Nat
  for +fits: {Nat.is_le(Nat.add(start, a), Nat.add(start, b)) == True{} : Bool}
  {Nat.is_le(a, b) == True{} : Bool}

def what_follows_fits(start, a, b, fits):
  match start:
    case 0n: fits
    case 1n+s: what_follows_fits(s, a, b, fits)

law a_block_within_the_room_is_small:
  for +layout: C.Layout
  for +bytes: Nat
  for +fits: {Nat.is_le(C.reach(layout, bytes), C.room_of(layout)) == True{} : Bool}
  {C.is_small(layout, bytes) == True{} : Bool}

def a_block_within_the_room_is_small(layout, bytes, fits):
  what_follows_fits(C.header_of(layout), C.search_of(layout, bytes), C.largest_of(layout), fits)

# What is left once a block has taken its cost still holds what the blocks
# after it reach.
law the_blocks_after_fit:
  for +layout: C.Layout
  for +bytes: Nat
  for +rest: Nat
  for +left: Nat
  for +small: {C.is_small(layout, bytes) == True{} : Bool}
  for +fits: {Nat.is_le(Nat.add(C.reach(layout, bytes), rest), left) == True{} : Bool}
  {Nat.is_le(rest, Nat.sub(left, C.cost(layout, bytes))) == True{} : Bool}

def the_blocks_after_fit(layout, bytes, rest, left, small, fits):
  +cost = C.cost(layout, bytes)
  +reach = C.reach(layout, bytes)
  O.the_rest_fits(cost, rest, left,
    O.onward(Nat.add(cost, rest), Nat.add(reach, rest), left,
      O.both_grow(cost, rest, reach, rest, C.a_small_block_reaches_no_less_than_its_cost(layout, bytes, small),
        O.same(rest)), fits))

# Blocks that reach no more than what is left of one pool take nothing more.
law one_pool_holds_the_rest:
  for +blocks: List<&2, Nat>
  for +left: Nat
  for +layout: C.Layout
  for +fits: {Nat.is_le(reach_of(blocks, layout), left) == True{} : Bool}
  for +inside: {Nat.is_le(left, C.room_of(layout)) == True{} : Bool}
  {C.place(blocks, left <> Nil{}, layout) == 0n : Nat}

def one_pool_holds_the_rest(blocks, left, layout, fits, inside):
  match blocks:
    case Nil{}: {==}
    case +bytes <> +rest:
      +reach = C.reach(layout, bytes)
      +later = reach_of(rest, layout)
      +pool = C.pool_of(layout)
      +room = C.room_of(layout)
      +cost = C.cost(layout, bytes)
      +here : {Nat.is_le(reach, left) == True{} : Bool} =
        O.onward(reach, Nat.add(reach, later), left, O.more_is_more(reach, later), fits)
      +small : {C.is_small(layout, bytes) == True{} : Bool} =
        a_block_within_the_room_is_small(layout, bytes, O.onward(reach, left, room, here, inside))
      +rooms : List<&2, Nat> = left <> Nil{}
      +after : List<&2, Nat> = Nat.sub(left, cost) <> Nil{}
      Equal.trans(Nat, C.place(bytes <> rest, rooms, layout), C.place(rest, after, layout), 0n,
        Equal.trans(Nat, C.place(bytes <> rest, rooms, layout),
          Nat.add(C.takes(True{}, C.fit_in(rooms, layout, bytes), pool, cost),
            C.place(rest, C.rooms_left(True{}, C.fit_in(rooms, layout, bytes), rooms, room, cost), layout)),
          C.place(rest, after, layout),
          Equal.cong(Bool, Nat, x => Nat.add(C.takes(x, C.fit_in(rooms, layout, bytes), pool, cost),
              C.place(rest, C.rooms_left(x, C.fit_in(rooms, layout, bytes), rooms, room, cost), layout)),
            C.is_small(layout, bytes), True{}, small),
          Equal.cong(Bool, Nat, x => Nat.add(C.takes(True{}, C.fit_or(x, after, left, C.Full{}), pool, cost),
              C.place(rest, C.rooms_left(True{}, C.fit_or(x, after, left, C.Full{}), rooms, room, cost), layout)),
            C.gives(layout, C.search_of(layout, bytes), left), True{},
            C.a_free_block_within_reach_is_always_found(layout, bytes, left, here))),
        one_pool_holds_the_rest(rest, Nat.sub(left, cost), layout,
          the_blocks_after_fit(layout, bytes, later, left, small, fits),
          O.onward(Nat.sub(left, cost), left, room, O.less_is_less(left, cost), inside)))

law one_pool_holds_them_all:
  for +first: Nat
  for +rest: List<&2, Nat>
  for +layout: C.Layout
  for +fits: {Nat.is_le(Nat.add(C.reach(layout, first), reach_of(rest, layout)), C.room_of(layout)) == True{} : Bool}
  {C.place(first <> rest, Nil{}, layout) == C.pool_of(layout) : Nat}

def one_pool_holds_them_all(first, rest, layout, fits):
  +reach = C.reach(layout, first)
  +later = reach_of(rest, layout)
  +pool = C.pool_of(layout)
  +room = C.room_of(layout)
  +cost = C.cost(layout, first)
  +small : {C.is_small(layout, first) == True{} : Bool} =
    a_block_within_the_room_is_small(layout, first,
      O.onward(reach, Nat.add(reach, later), room, O.more_is_more(reach, later), fits))
  +after : List<&2, Nat> = Nat.sub(room, cost) <> Nil{}
  Equal.trans(Nat, C.place(first <> rest, Nil{}, layout), Nat.add(pool, C.place(rest, after, layout)), pool,
    Equal.cong(Bool, Nat, x => Nat.add(C.takes(x, C.Full{}, pool, cost),
        C.place(rest, C.rooms_left(x, C.Full{}, Nil{}, room, cost), layout)),
      C.is_small(layout, first), True{}, small),
    Equal.trans(Nat, Nat.add(pool, C.place(rest, after, layout)), Nat.add(pool, 0n), pool,
      Equal.cong(Nat, Nat, x => Nat.add(pool, x), C.place(rest, after, layout), 0n,
        one_pool_holds_the_rest(rest, Nat.sub(room, cost), layout,
          the_blocks_after_fit(layout, first, later, room, small, fits), O.less_is_less(room, cost))),
      O.nothing_more(pool)))

law any_order_fits:
  for +order: C.Order
  for +layout: C.Layout
  for +frame: Nat
  for +head: Nat
  for +shared: {C.together(layout, frame, head) == True{} : Bool}
  {Nat.is_le(reach_of(C.blocks(order, frame, head), layout), C.room_of(layout)) == True{} : Bool}

def any_order_fits(order, layout, frame, head, shared):
  +each = C.reach(layout, frame)
  +top = C.reach(layout, head)
  +sums = sum(C.blocks(order, each, top))
  %Equal.sym(Nat, reach_of(C.blocks(order, frame, head), layout), sums,
    any_order_sums_the_reach(order, layout, frame, head)) : {Nat.is_le(_, C.room_of(layout)) == True{} : Bool}
  %Equal.sym(Nat, sums, Nat.add(Nat.add(each, each), top), any_order_adds_up(order, each, top)) : {
    Nat.is_le(_, C.room_of(layout)) == True{} : Bool}
  shared

law any_order_shares_one_pool:
  for +order: C.Order
  for +layout: C.Layout
  for +frame: Nat
  for +head: Nat
  for +shared: {C.together(layout, frame, head) == True{} : Bool}
  {C.place(C.blocks(order, frame, head), Nil{}, layout) == C.pool_of(layout) : Nat}

def any_order_shares_one_pool(order, layout, frame, head, shared):
  match order:
    case C.HeadFirst{}:
      one_pool_holds_them_all(head, [frame, frame], layout, any_order_fits(C.HeadFirst{}, layout, frame, head, shared))
    case C.HeadBetween{}:
      one_pool_holds_them_all(frame, [head, frame], layout, any_order_fits(C.HeadBetween{}, layout, frame, head, shared))
    case C.HeadLast{}:
      one_pool_holds_them_all(frame, [frame, head], layout, any_order_fits(C.HeadLast{}, layout, frame, head, shared))

law not_more_is_within:
  for +a: Nat
  for +b: Nat
  for +no: {Nat.is_le(1n+b, a) == False{} : Bool}
  {Nat.is_le(a, b) == True{} : Bool}

def not_more_is_within(a, b, no):
  match a b:
    case 0n +b: O.least(b)
    case 1n+x 0n: true_is_not_false(False{}, True{}, Nat.is_le(0n, x), O.least(x), no)
    case 1n+x 1n+y: not_more_is_within(x, y, no)

law more_is_not_less:
  for +a: Nat
  for +b: Nat
  for +more: {Nat.is_le(1n+a, b) == True{} : Bool}
  {Nat.is_le(a, b) == True{} : Bool}

def more_is_not_less(a, b, more):
  O.onward(a, 1n+a, b, O.one_more(a), more)

law three_within:
  for +a: Nat
  for +b: Nat
  for +c: Nat
  for +d: Nat
  for +one: {Nat.is_le(a, c) == True{} : Bool}
  for +two: {Nat.is_le(b, d) == True{} : Bool}
  {Nat.is_le(Nat.add(Nat.add(a, a), b), Nat.add(Nat.add(c, c), d)) == True{} : Bool}

def three_within(a, b, c, d, one, two):
  O.both_grow(Nat.add(a, a), b, Nat.add(c, c), d, O.both_grow(a, a, c, c, one, one), two)

law a_small_block_costs_no_more_than_the_room:
  for +layout: C.Layout
  for +bytes: Nat
  for +small: {C.is_small(layout, bytes) == True{} : Bool}
  {Nat.is_le(C.cost(layout, bytes), C.room_of(layout)) == True{} : Bool}

def a_small_block_costs_no_more_than_the_room(layout, bytes, small):
  +header = C.header_of(layout)
  O.onward(C.cost(layout, bytes), C.reach(layout, bytes), C.room_of(layout),
    C.a_small_block_reaches_no_less_than_its_cost(layout, bytes, small),
    O.both_grow(header, C.search_of(layout, bytes), header, C.largest_of(layout), O.same(header), small))

law a_small_block_costs_no_more_than_a_pool:
  for +layout: C.Layout
  for +bytes: Nat
  for +inside: {Nat.is_le(1n+C.room_of(layout), C.pool_of(layout)) == True{} : Bool}
  for +small: {C.is_small(layout, bytes) == True{} : Bool}
  {Nat.is_le(C.cost(layout, bytes), C.pool_of(layout)) == True{} : Bool}

def a_small_block_costs_no_more_than_a_pool(layout, bytes, inside, small):
  +room = C.room_of(layout)
  +pool = C.pool_of(layout)
  O.onward(C.cost(layout, bytes), room, pool, a_small_block_costs_no_more_than_the_room(layout, bytes, small),
    more_is_not_less(room, pool, inside))

law blocks_that_share_cost_no_more_than_the_room:
  for +layout: C.Layout
  for +frame: Nat
  for +head: Nat
  for +shared: {C.together(layout, frame, head) == True{} : Bool}
  {Nat.is_le(Nat.add(Nat.add(C.cost(layout, frame), C.cost(layout, frame)), C.cost(layout, head)), C.room_of(layout)) ==
    True{} : Bool}

def blocks_that_share_cost_no_more_than_the_room(layout, frame, head, shared):
  +each = C.reach(layout, frame)
  +top = C.reach(layout, head)
  +both = Nat.add(each, each)
  +room = C.room_of(layout)
  +all = Nat.add(both, top)
  O.onward(Nat.add(Nat.add(C.cost(layout, frame), C.cost(layout, frame)), C.cost(layout, head)), all, room,
    three_within(C.cost(layout, frame), C.cost(layout, head), each, top,
      C.a_small_block_reaches_no_less_than_its_cost(layout, frame,
        a_block_within_the_room_is_small(layout, frame,
          O.onward(each, all, room, O.onward(each, both, all, O.more_is_more(each, each), O.more_is_more(both, top)),
            shared))),
      C.a_small_block_reaches_no_less_than_its_cost(layout, head,
        a_block_within_the_room_is_small(layout, head, O.onward(top, all, room, O.more_before(both, top), shared)))),
    shared)

law the_pools_are_within:
  for +alone: Bool
  for +shares: Bool
  for +order: C.Order
  for +layout: C.Layout
  for +frame: Nat
  for +head: Nat
  for +inside: {Nat.is_le(1n+C.room_of(layout), C.pool_of(layout)) == True{} : Bool}
  for +small: {C.is_small(layout, head) == True{} : Bool}
  for +one: {Nat.is_le(1n+C.pool_of(layout), C.cost(layout, frame)) == alone : Bool}
  for +two: {C.together(layout, frame, head) == shares : Bool}
  {Nat.is_le(C.place(C.blocks(order, frame, head), Nil{}, layout),
    C.band_as(alone, shares, C.pool_of(layout), C.cost(layout, frame))) == True{} : Bool}

def the_pools_are_within(alone, shares, order, layout, frame, head, inside, small, one, two):
  match alone shares:
    case True{} _:
      O.onward(C.place(C.blocks(order, frame, head), Nil{}, layout),
        Nat.add(Nat.add(most_for(layout, frame), most_for(layout, frame)), most_for(layout, head)),
        Nat.add(Nat.add(C.cost(layout, frame), C.cost(layout, frame)), C.pool_of(layout)),
        any_order_takes_no_more(order, layout, frame, head),
        three_within(most_for(layout, frame), most_for(layout, head), C.cost(layout, frame), C.pool_of(layout),
          the_most_is_within(C.is_small(layout, frame), C.pool_of(layout), C.cost(layout, frame), C.cost(layout, frame),
            more_is_not_less(C.pool_of(layout), C.cost(layout, frame), one), O.same(C.cost(layout, frame))),
          the_most_is_within(C.is_small(layout, head), C.pool_of(layout), C.cost(layout, head), C.pool_of(layout),
            O.same(C.pool_of(layout)), a_small_block_costs_no_more_than_a_pool(layout, head, inside, small))))
    case False{} True{}:
      %Equal.sym(Nat, C.place(C.blocks(order, frame, head), Nil{}, layout), C.pool_of(layout),
        any_order_shares_one_pool(order, layout, frame, head, two)) : {Nat.is_le(_, C.pool_of(layout)) == True{} : Bool}
      O.same(C.pool_of(layout))
    case False{} False{}:
      O.onward(C.place(C.blocks(order, frame, head), Nil{}, layout),
        Nat.add(Nat.add(most_for(layout, frame), most_for(layout, frame)), most_for(layout, head)),
        Nat.add(Nat.add(C.pool_of(layout), C.pool_of(layout)), C.pool_of(layout)),
        any_order_takes_no_more(order, layout, frame, head),
        three_within(most_for(layout, frame), most_for(layout, head), C.pool_of(layout), C.pool_of(layout),
          the_most_is_within(C.is_small(layout, frame), C.pool_of(layout), C.cost(layout, frame), C.pool_of(layout),
            O.same(C.pool_of(layout)), not_more_is_within(C.cost(layout, frame), C.pool_of(layout), one)),
          the_most_is_within(C.is_small(layout, head), C.pool_of(layout), C.cost(layout, head), C.pool_of(layout),
            O.same(C.pool_of(layout)), a_small_block_costs_no_more_than_a_pool(layout, head, inside, small))))

def C.the_band_holds_the_pools_of_two_frames_and_a_head(order, layout, frame, head, inside, small):
  the_pools_are_within(Nat.is_le(1n+C.pool_of(layout), C.cost(layout, frame)), C.together(layout, frame, head), order,
    layout, frame, head, inside, small, {==}, {==})

law the_count_is_within:
  for +alone: Bool
  for +shares: Bool
  for +layout: C.Layout
  for +frame: Nat
  for +head: Nat
  for +inside: {Nat.is_le(1n+C.room_of(layout), C.pool_of(layout)) == True{} : Bool}
  for +small: {C.is_small(layout, head) == True{} : Bool}
  for +one: {Nat.is_le(1n+C.pool_of(layout), C.cost(layout, frame)) == alone : Bool}
  for +two: {C.together(layout, frame, head) == shares : Bool}
  {Nat.is_le(Nat.add(Nat.add(C.cost(layout, frame), C.cost(layout, frame)), C.cost(layout, head)),
    C.band_as(alone, shares, C.pool_of(layout), C.cost(layout, frame))) == True{} : Bool}

def the_count_is_within(alone, shares, layout, frame, head, inside, small, one, two):
  match alone shares:
    case True{} _:
      three_within(C.cost(layout, frame), C.cost(layout, head), C.cost(layout, frame), C.pool_of(layout),
        O.same(C.cost(layout, frame)), a_small_block_costs_no_more_than_a_pool(layout, head, inside, small))
    case False{} True{}:
      O.onward(Nat.add(Nat.add(C.cost(layout, frame), C.cost(layout, frame)), C.cost(layout, head)), C.room_of(layout),
        C.pool_of(layout), blocks_that_share_cost_no_more_than_the_room(layout, frame, head, two),
        more_is_not_less(C.room_of(layout), C.pool_of(layout), inside))
    case False{} False{}:
      three_within(C.cost(layout, frame), C.cost(layout, head), C.pool_of(layout), C.pool_of(layout),
        not_more_is_within(C.cost(layout, frame), C.pool_of(layout), one),
        a_small_block_costs_no_more_than_a_pool(layout, head, inside, small))

def C.the_band_holds_the_count_of_two_frames_and_a_head(layout, frame, head, inside, small):
  the_count_is_within(Nat.is_le(1n+C.pool_of(layout), C.cost(layout, frame)), C.together(layout, frame, head), layout,
    frame, head, inside, small, {==}, {==})

law no_more_than_itself:
  for +a: Nat
  {Nat.is_le(1n+a, a) == False{} : Bool}

def no_more_than_itself(a):
  match a:
    case 0n: {==}
    case 1n+n: no_more_than_itself(n)

law one_pool_is_the_band:
  for +alone: Bool
  for +pool: Nat
  for +each: Nat
  for +fits: {Nat.is_le(each, pool) == True{} : Bool}
  for +one: {Nat.is_le(1n+pool, each) == alone : Bool}
  {C.band_as(alone, True{}, pool, each) == pool : Nat}

def one_pool_is_the_band(alone, pool, each, fits, one):
  match alone:
    case False{}: {==}
    case True{}:
      Equal.cong(Bool, Nat, x => Bool.pick(Nat, x, pool, Nat.add(Nat.add(each, each), pool)), False{}, True{},
        Equal.trans(Bool, False{}, Nat.is_le(1n+pool, pool), True{},
          Equal.sym(Bool, Nat.is_le(1n+pool, pool), False{}, no_more_than_itself(pool)),
          O.onward(1n+pool, each, pool, one, fits)))

def C.the_band_is_one_pool_when_one_pool_holds_all_three(order, layout, frame, head, inside, shared):
  +pool = C.pool_of(layout)
  +room = C.room_of(layout)
  +each = C.cost(layout, frame)
  +both = Nat.add(each, each)
  +all = Nat.add(both, C.cost(layout, head))
  +alone = Nat.is_le(1n+pool, each)
  +taken = C.place(C.blocks(order, frame, head), Nil{}, layout)
  Equal.trans(Nat, C.band(layout, frame, head), pool, taken,
    Equal.trans(Nat, C.band(layout, frame, head), C.band_as(alone, True{}, pool, each), pool,
      Equal.cong(Bool, Nat, x => C.band_as(alone, x, pool, each), C.together(layout, frame, head), True{}, shared),
      one_pool_is_the_band(alone, pool, each,
        O.onward(each, all, pool, O.onward(each, both, all, O.more_is_more(each, each),
            O.more_is_more(both, C.cost(layout, head))),
          O.onward(all, room, pool, blocks_that_share_cost_no_more_than_the_room(layout, frame, head, shared),
            more_is_not_less(room, pool, inside))), {==})),
    Equal.sym(Nat, taken, pool, any_order_shares_one_pool(order, layout, frame, head, shared)))

law a_larger_cost_has_no_smaller_band:
  for +alone: Bool
  for +shares: Bool
  for +then_alone: Bool
  for +then_shares: Bool
  for +pool: Nat
  for +room: Nat
  for +each: Nat
  for +larger: Nat
  for +near: Nat
  for +far: Nat
  for +head: Nat
  for +one: {Nat.is_le(1n+pool, each) == alone : Bool}
  for +two: {Nat.is_le(Nat.add(Nat.add(near, near), head), room) == shares : Bool}
  for +three: {Nat.is_le(1n+pool, larger) == then_alone : Bool}
  for +four: {Nat.is_le(Nat.add(Nat.add(far, far), head), room) == then_shares : Bool}
  for +grows: {Nat.is_le(each, larger) == True{} : Bool}
  for +farther: {Nat.is_le(near, far) == True{} : Bool}
  {Nat.is_le(C.band_as(alone, shares, pool, each), C.band_as(then_alone, then_shares, pool, larger)) == True{} : Bool}

def a_larger_cost_has_no_smaller_band(alone, shares, then_alone, then_shares, pool, room, each, larger, near, far, head,
  one, two, three, four, grows, farther):
  match alone shares then_alone then_shares:
    case True{} _ True{} _: three_within(each, pool, larger, pool, grows, O.same(pool))
    case True{} _ False{} +after:
      true_is_not_false(Nat.is_le(Nat.add(Nat.add(each, each), pool), C.band_as(False{}, after, pool, larger)), True{},
        Nat.is_le(1n+pool, larger), O.onward(1n+pool, each, larger, one, grows), three)
    case False{} True{} True{} _: O.more_before(Nat.add(larger, larger), pool)
    case False{} True{} False{} True{}: O.same(pool)
    case False{} True{} False{} False{}: O.more_before(Nat.add(pool, pool), pool)
    case False{} False{} True{} _:
      three_within(pool, pool, larger, pool, more_is_not_less(pool, larger, three), O.same(pool))
    case False{} False{} False{} True{}:
      true_is_not_false(Nat.is_le(Nat.add(Nat.add(pool, pool), pool), pool), True{},
        Nat.is_le(Nat.add(Nat.add(near, near), head), room),
        O.onward(Nat.add(Nat.add(near, near), head), Nat.add(Nat.add(far, far), head), room,
          three_within(near, head, far, head, farther, O.same(head)), four), two)
    case False{} False{} False{} False{}: O.same(Nat.add(Nat.add(pool, pool), pool))

def C.the_band_never_drops_as_the_frame_cap_grows(layout, frame, extra, head):
  +more = Nat.add(frame, extra)
  +pool = C.pool_of(layout)
  +each = C.cost(layout, frame)
  +larger = C.cost(layout, more)
  +header = C.header_of(layout)
  a_larger_cost_has_no_smaller_band(Nat.is_le(1n+pool, each), C.together(layout, frame, head), Nat.is_le(1n+pool, larger),
    C.together(layout, more, head), pool, C.room_of(layout), each, larger, C.reach(layout, frame), C.reach(layout, more),
    C.reach(layout, head), {==}, {==}, {==}, {==}, C.a_larger_request_costs_no_less(layout, frame, extra),
    O.both_grow(header, C.search_of(layout, frame), header, C.search_of(layout, more), O.same(header),
      a_larger_request_searches_no_lower(layout, frame, extra)))

def C.each_band_is_reached(): {==}

def C.three_blocks_that_fit_exactly_can_take_two_pools(): {==}

def C.a_split_can_leave_a_whole_lead(payload, alignment, least, grain):
  O.both_grow(Nat.add(payload, alignment), least, Nat.add(payload, alignment), C.round_up(least, grain),
    O.same(Nat.add(payload, alignment)), C.rounding_up_loses_nothing(grain, least))

def C.lead_rounding_costs_less_than_one_unit(payload, alignment, least, grain):
  O.both_grow(Nat.add(payload, alignment), C.round_up(least, grain), Nat.add(payload, alignment), Nat.add(least, grain),
    O.same(Nat.add(payload, alignment)), C.rounding_up_adds_less_than_one_width(grain, least))

def C.the_short_header_still_takes_two_units_of_lead(payload, alignment): {==}

def C.the_band_also_holds_the_copy_rounded_with_its_head(each, pool, copy):
  O.both_grow(each, copy, each, Nat.max(Nat.add(each, pool), copy), O.same(each),
    O.second_is_no_more_than_the_larger(Nat.add(each, pool), copy))

def C.the_copy_budget_preserves_the_room_for_a_separate_head(each, pool, copy):
  O.both_grow(each, Nat.add(each, pool), each, Nat.max(Nat.add(each, pool), copy), O.same(each),
    O.first_is_no_more_than_the_larger(Nat.add(each, pool), copy))
