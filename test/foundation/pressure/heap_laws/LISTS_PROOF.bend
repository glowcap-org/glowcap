import Base
import ./LAWS.bend as L
import ./LISTS.bend as T
import ./PEAK_PROOF.bend as K
import ./ORDER.bend as O

law the_other_way_round:
  for +a: Nat
  for +b: Nat
  for +one: {Nat.is_eq(a, b) == True{} : Bool}
  {Nat.is_eq(b, a) == True{} : Bool}

def the_other_way_round(a, b, one):
  %K.equal_means_the_same(a, b, one) : {Nat.is_eq(_, a) == True{} : Bool}
  K.a_number_is_itself(a)

# An entry that names one block names another only if they are the same.
law one_name_one_block:
  for +a: Nat
  for +b: Nat
  for +pool: Nat
  for +place: Nat
  for +wanted: Nat
  for +there: Nat
  for +one: {Bool.and(Nat.is_eq(a, pool), Nat.is_eq(b, place)) == True{} : Bool}
  {Bool.and(Nat.is_eq(a, wanted), Nat.is_eq(b, there)) == Bool.and(Nat.is_eq(pool, wanted), Nat.is_eq(place, there)) :
    Bool}

def one_name_one_block(a, b, pool, place, wanted, there, one):
  +same_pool = K.equal_means_the_same(a, pool, O.first_of_both(Nat.is_eq(a, pool), Nat.is_eq(b, place), one))
  +same_place = K.equal_means_the_same(b, place, O.second_of_both(Nat.is_eq(a, pool), Nat.is_eq(b, place), one))
  Equal.trans(Bool, Bool.and(Nat.is_eq(a, wanted), Nat.is_eq(b, there)),
    Bool.and(Nat.is_eq(pool, wanted), Nat.is_eq(b, there)), Bool.and(Nat.is_eq(pool, wanted), Nat.is_eq(place, there)),
    Equal.cong(Nat, Bool, x => Bool.and(Nat.is_eq(x, wanted), Nat.is_eq(b, there)), a, pool, same_pool),
    Equal.cong(Nat, Bool, x => Bool.and(Nat.is_eq(pool, wanted), Nat.is_eq(x, there)), b, place, same_place))

law both_ways_round:
  for +a: Nat
  for +b: Nat
  for +c: Nat
  for +d: Nat
  for +one: {Bool.and(Nat.is_eq(a, c), Nat.is_eq(b, d)) == True{} : Bool}
  {Bool.and(Nat.is_eq(c, a), Nat.is_eq(d, b)) == True{} : Bool}

def both_ways_round(a, b, c, d, one):
  +first = the_other_way_round(a, c, O.first_of_both(Nat.is_eq(a, c), Nat.is_eq(b, d), one))
  +second = the_other_way_round(b, d, O.second_of_both(Nat.is_eq(a, c), Nat.is_eq(b, d), one))
  %Equal.sym(Bool, Nat.is_eq(c, a), True{}, first) : {Bool.and(_, Nat.is_eq(d, b)) == True{} : Bool}
  second

def count(+pool: Nat, +place: Nat, list: List<&2, T.Entry>) -> Nat:
  T.times(pool, place, list)

def either(yes: Bool, a: Nat, b: Nat) -> Nat:
  match yes:
    case True{}: a
    case False{}: b

law no_such_entry:
  for +a: Nat
  for +b: Nat
  for +clash: {True{} == False{} : Bool}
  {a == b : Nat}

def no_such_entry(a, b, clash):
  Equal.cong(Bool, Nat, x => either(x, a, b), True{}, False{}, clash)

law flags_agree:
  for +a: Nat
  for +b: Nat
  for +pool: Nat
  for +place: Nat
  for +wanted: Nat
  for +there: Nat
  for +counted: Bool
  for +same: Bool
  for +told_gone: {Bool.and(Nat.is_eq(a, pool), Nat.is_eq(b, place)) == True{} : Bool}
  for +told_counted: {Bool.and(Nat.is_eq(a, wanted), Nat.is_eq(b, there)) == counted : Bool}
  for +told_same: {Bool.and(Nat.is_eq(pool, wanted), Nat.is_eq(place, there)) == same : Bool}
  {counted == same : Bool}

def flags_agree(a, b, pool, place, wanted, there, counted, same, told_gone, told_counted, told_same):
  +one = Bool.and(Nat.is_eq(a, wanted), Nat.is_eq(b, there))
  +two = Bool.and(Nat.is_eq(pool, wanted), Nat.is_eq(place, there))
  Equal.trans(Bool, counted, one, same, Equal.sym(Bool, one, counted, told_counted),
    Equal.trans(Bool, one, two, same, one_name_one_block(a, b, pool, place, wanted, there, told_gone), told_same))

# `gone` says the entry is the one taken off, `counted` that it names the
# block being counted, and `same` that the two blocks are one.
law one_entry_less:
  for +gone: Bool
  for +counted: Bool
  for +same: Bool
  for +a: Nat
  for +b: Nat
  for +pool: Nat
  for +place: Nat
  for +wanted: Nat
  for +there: Nat
  for +rest: List<&2, T.Entry>
  for +told_gone: {Bool.and(Nat.is_eq(a, pool), Nat.is_eq(b, place)) == gone : Bool}
  for +told_counted: {Bool.and(Nat.is_eq(a, wanted), Nat.is_eq(b, there)) == counted : Bool}
  for +told_same: {Bool.and(Nat.is_eq(pool, wanted), Nat.is_eq(place, there)) == same : Bool}
  for +later: {T.times(wanted, there, T.unlink(pool, place, rest)) ==
    Nat.sub(T.times(wanted, there, rest), T.one_if(same)) : Nat}
  {T.times(wanted, there, T.rest_or(gone, rest, T.Entry{a, b} <> T.unlink(pool, place, rest))) ==
    Nat.sub(Nat.add(T.one_if(counted), T.times(wanted, there, rest)), T.one_if(same)) : Nat}

law one_entry_stays:
  for +flag: Bool
  for +counted: Bool
  for +less: Nat
  for +told: {flag == counted : Bool}
  {Nat.add(T.one_if(flag), less) == Nat.add(T.one_if(counted), less) : Nat}

def one_entry_stays(flag, counted, less, told):
  Equal.cong(Bool, Nat, x => Nat.add(T.one_if(x), less), flag, counted, told)

def one_entry_less(gone, counted, same, a, b, pool, place, wanted, there, rest, told_gone, told_counted, told_same, later):
  match gone counted same:
    case True{} True{} True{}: Equal.sym(Nat, Nat.sub(count(wanted, there, rest), 0n), count(wanted, there, rest),
      O.nothing_taken(count(wanted, there, rest)))
    case True{} False{} False{}: Equal.sym(Nat, Nat.sub(count(wanted, there, rest), 0n), count(wanted, there, rest),
      O.nothing_taken(count(wanted, there, rest)))
    case True{} True{} False{}:
      no_such_entry(count(wanted, there, rest), Nat.sub(1n+count(wanted, there, rest), 0n),
        flags_agree(a, b, pool, place, wanted, there, True{}, False{}, told_gone, told_counted, told_same))
    case True{} False{} True{}:
      no_such_entry(count(wanted, there, rest), Nat.sub(count(wanted, there, rest), 1n),
        Equal.sym(Bool, False{}, True{},
          flags_agree(a, b, pool, place, wanted, there, False{}, True{}, told_gone, told_counted, told_same)))
    case False{} False{} +same:
      +less = count(wanted, there, T.unlink(pool, place, rest))
      Equal.trans(Nat, Nat.add(T.one_if(Bool.and(Nat.is_eq(a, wanted), Nat.is_eq(b, there))), less), less,
        Nat.sub(count(wanted, there, rest), T.one_if(same)),
        one_entry_stays(Bool.and(Nat.is_eq(a, wanted), Nat.is_eq(b, there)), False{}, less, told_counted), later)
    case False{} True{} False{}:
      +less = count(wanted, there, T.unlink(pool, place, rest))
      +all = count(wanted, there, rest)
      Equal.trans(Nat, Nat.add(T.one_if(Bool.and(Nat.is_eq(a, wanted), Nat.is_eq(b, there))), less), 1n+less, 1n+all,
        one_entry_stays(Bool.and(Nat.is_eq(a, wanted), Nat.is_eq(b, there)), True{}, less, told_counted),
        Equal.cong(Nat, Nat, x => 1n+x, less, all, Equal.trans(Nat, less, Nat.sub(all, 0n), all, later, O.nothing_taken(all))))
    case False{} True{} True{}:
      no_such_entry(Nat.add(T.one_if(Bool.and(Nat.is_eq(a, wanted), Nat.is_eq(b, there))),
          count(wanted, there, T.unlink(pool, place, rest))), Nat.sub(1n+count(wanted, there, rest), 1n),
        Equal.trans(Bool, True{}, Bool.and(Nat.is_eq(a, pool), Nat.is_eq(b, place)), False{},
          Equal.sym(Bool, Bool.and(Nat.is_eq(a, pool), Nat.is_eq(b, place)), True{},
            Equal.trans(Bool, Bool.and(Nat.is_eq(a, pool), Nat.is_eq(b, place)),
              Bool.and(Nat.is_eq(wanted, pool), Nat.is_eq(there, place)), True{},
              one_name_one_block(a, b, wanted, there, pool, place, told_counted),
              both_ways_round(pool, place, wanted, there, told_same))), told_gone))

law nothing_from_nothing:
  for +a: Nat
  {0n == Nat.sub(0n, a) : Nat}

def nothing_from_nothing(a):
  match a:
    case 0n: {==}
    case 1n+_: {==}

law unlinking_takes_one_entry:
  for +pool: Nat
  for +place: Nat
  for +wanted: Nat
  for +there: Nat
  for +list: List<&2, T.Entry>
  {T.times(wanted, there, T.unlink(pool, place, list)) ==
    Nat.sub(T.times(wanted, there, list), T.one_if(Bool.and(Nat.is_eq(pool, wanted), Nat.is_eq(place, there)))) : Nat}

def unlinking_takes_one_entry(pool, place, wanted, there, list):
  match list:
    case Nil{}: nothing_from_nothing(T.one_if(Bool.and(Nat.is_eq(pool, wanted), Nat.is_eq(place, there))))
    case T.Entry{+a, +b} <> +rest:
      one_entry_less(Bool.and(Nat.is_eq(a, pool), Nat.is_eq(b, place)), Bool.and(Nat.is_eq(a, wanted), Nat.is_eq(b, there)),
        Bool.and(Nat.is_eq(pool, wanted), Nat.is_eq(place, there)), a, b, pool, place, wanted, there, rest, {==}, {==}, {==},
        unlinking_takes_one_entry(pool, place, wanted, there, rest))

law taking_twice:
  for +a: Nat
  for +b: Nat
  for +c: Nat
  {Nat.sub(Nat.sub(a, b), c) == Nat.sub(a, Nat.add(b, c)) : Nat}

def taking_twice(a, b, c):
  match a b:
    case +a 0n: Equal.cong(Nat, Nat, x => Nat.sub(x, c), Nat.sub(a, 0n), a, O.nothing_taken(a))
    case 0n 1n+_: Equal.sym(Nat, 0n, Nat.sub(0n, c), nothing_from_nothing(c))
    case 1n+ +n 1n+ +m: taking_twice(n, m, c)

law none_taken:
  for +a: Nat
  {a == Nat.sub(a, 0n) : Nat}

def none_taken(a): Equal.sym(Nat, Nat.sub(a, 0n), a, O.nothing_taken(a))

law one_block_off_its_list:
  for +sort: T.Sort
  for +pool: Nat
  for +place: Nat
  for +block: L.Block
  for +lists: T.Lists
  for +wanted: Nat
  for +there: Nat
  {T.times(wanted, there, T.entries(sort, T.strip_one(pool, place, block, lists))) ==
    Nat.sub(T.times(wanted, there, T.entries(sort, lists)), taken(sort, block, pool, place, wanted, there)) : Nat}

def taken(sort: T.Sort, block: L.Block, +pool: Nat, +place: Nat, +wanted: Nat, +there: Nat) -> Nat:
  T.one_if(Bool.and(T.is_of(sort, block), Bool.and(Nat.is_eq(pool, wanted), Nat.is_eq(place, there))))

def one_block_off_its_list(sort, pool, place, block, lists, wanted, there):
  match sort block lists:
    case T.OfFree{} L.Free{_} T.Lists{+free, _}: unlinking_takes_one_entry(pool, place, wanted, there, free)
    case T.OfKept{} L.Kept{_} T.Lists{_, +kept}: unlinking_takes_one_entry(pool, place, wanted, there, kept)
    case T.OfFree{} L.Kept{_} T.Lists{+free, _}: none_taken(T.times(wanted, there, free))
    case T.OfFree{} L.Used{_} T.Lists{+free, _}: none_taken(T.times(wanted, there, free))
    case T.OfKept{} L.Free{_} T.Lists{_, +kept}: none_taken(T.times(wanted, there, kept))
    case T.OfKept{} L.Used{_} T.Lists{_, +kept}: none_taken(T.times(wanted, there, kept))

# What the walk takes of one block, over the whole pool.
def all_taken(+sort: T.Sort, blocks: List<&2, L.Block>, +pool: Nat, +place: Nat, +wanted: Nat, +there: Nat) -> Nat:
  match blocks:
    case Nil{}: 0n
    case block <> rest:
      Nat.add(taken(sort, block, pool, place, wanted, there), all_taken(sort, rest, pool, 1n+place, wanted, there))

law a_walk_takes_each_block_off:
  for +sort: T.Sort
  for +pool: Nat
  for +blocks: List<&2, L.Block>
  for +place: Nat
  for +lists: T.Lists
  for +wanted: Nat
  for +there: Nat
  {T.times(wanted, there, T.entries(sort, T.strip_from(pool, blocks, place, lists))) ==
    Nat.sub(T.times(wanted, there, T.entries(sort, lists)), all_taken(sort, blocks, pool, place, wanted, there)) : Nat}

def a_walk_takes_each_block_off(sort, pool, blocks, place, lists, wanted, there):
  match blocks:
    case Nil{}: none_taken(T.times(wanted, there, T.entries(sort, lists)))
    case +block <> +rest:
      +next = T.strip_one(pool, place, block, lists)
      +had = T.times(wanted, there, T.entries(sort, lists))
      +one = taken(sort, block, pool, place, wanted, there)
      +more = all_taken(sort, rest, pool, 1n+place, wanted, there)
      Equal.trans(Nat, T.times(wanted, there, T.entries(sort, T.strip_from(pool, rest, 1n+place, next))),
        Nat.sub(T.times(wanted, there, T.entries(sort, next)), more), Nat.sub(had, Nat.add(one, more)),
        a_walk_takes_each_block_off(sort, pool, rest, 1n+place, next, wanted, there),
        Equal.trans(Nat, Nat.sub(T.times(wanted, there, T.entries(sort, next)), more), Nat.sub(Nat.sub(had, one), more),
          Nat.sub(had, Nat.add(one, more)),
          Equal.cong(Nat, Nat, x => Nat.sub(x, more), T.times(wanted, there, T.entries(sort, next)), Nat.sub(had, one),
            one_block_off_its_list(sort, pool, place, block, lists, wanted, there)), taking_twice(had, one, more)))

law the_walk_takes_what_is_due:
  for +sort: T.Sort
  for +blocks: List<&2, L.Block>
  for +pool: Nat
  for +from: Nat
  for +there: Nat
  {all_taken(sort, blocks, pool, from, pool, there) == T.due(sort, blocks, there, from) : Nat}

def the_walk_takes_what_is_due(sort, blocks, pool, from, there):
  match blocks:
    case Nil{}: {==}
    case +block <> +rest:
      +more = all_taken(sort, rest, pool, 1n+from, pool, there)
      +one = T.one_if(Bool.and(T.is_of(sort, block), Nat.is_eq(from, there)))
      Equal.trans(Nat, Nat.add(taken(sort, block, pool, from, pool, there), more), Nat.add(one, more),
        Nat.add(one, T.due(sort, rest, there, 1n+from)),
        Equal.cong(Bool, Nat, x => Nat.add(T.one_if(Bool.and(T.is_of(sort, block), Bool.and(x, Nat.is_eq(from, there)))), more),
          Nat.is_eq(pool, pool), True{}, K.a_number_is_itself(pool)),
        Equal.cong(Nat, Nat, x => Nat.add(one, x), more, T.due(sort, rest, there, 1n+from),
          the_walk_takes_what_is_due(sort, rest, pool, 1n+from, there)))

law nothing_is_left:
  for +a: Nat
  {Nat.sub(a, a) == 0n : Nat}

def nothing_is_left(a):
  match a:
    case 0n: {==}
    case 1n+ +n: nothing_is_left(n)

def T.a_stripped_pool_leaves_no_entry(sort, pool, blocks, lists, place, listed):
  +had = T.times(pool, place, T.entries(sort, lists))
  +all = all_taken(sort, blocks, pool, 0n, pool, place)
  Equal.trans(Nat, T.times(pool, place, T.entries(sort, T.strip(pool, blocks, lists))), Nat.sub(had, all), 0n,
    a_walk_takes_each_block_off(sort, pool, blocks, 0n, lists, pool, place),
    Equal.trans(Nat, Nat.sub(had, all), Nat.sub(all, all), 0n,
      Equal.cong(Nat, Nat, x => Nat.sub(x, all), had, all,
        Equal.trans(Nat, had, T.due(sort, blocks, place, 0n), all, listed,
          Equal.sym(Nat, all, T.due(sort, blocks, place, 0n), the_walk_takes_what_is_due(sort, blocks, pool, 0n, place)))),
      nothing_is_left(all)))

law a_block_of_another_pool:
  for +mine: Bool
  for +there: Bool
  {T.one_if(Bool.and(mine, Bool.and(False{}, there))) == 0n : Nat}

def a_block_of_another_pool(mine, there):
  match mine:
    case True{}: {==}
    case False{}: {==}

law a_walk_takes_nothing_of_another_pool:
  for +sort: T.Sort
  for +blocks: List<&2, L.Block>
  for +pool: Nat
  for +from: Nat
  for +other: Nat
  for +there: Nat
  for +apart: {Nat.is_eq(pool, other) == False{} : Bool}
  {all_taken(sort, blocks, pool, from, other, there) == 0n : Nat}

def a_walk_takes_nothing_of_another_pool(sort, blocks, pool, from, other, there, apart):
  match blocks:
    case Nil{}: {==}
    case +block <> +rest:
      +mine = T.is_of(sort, block)
      +here = Nat.is_eq(from, there)
      +more = all_taken(sort, rest, pool, 1n+from, other, there)
      %Equal.sym(Bool, Nat.is_eq(pool, other), False{}, apart) : {
        Nat.add(T.one_if(Bool.and(mine, Bool.and(_, here))), more) == 0n : Nat}
      %Equal.sym(Nat, T.one_if(Bool.and(mine, Bool.and(False{}, here))), 0n, a_block_of_another_pool(mine, here)) : {
        Nat.add(_, more) == 0n : Nat}
      a_walk_takes_nothing_of_another_pool(sort, rest, pool, 1n+from, other, there, apart)

def T.a_stripped_pool_leaves_the_other_pools_listed(sort, pool, blocks, lists, other, place, apart):
  +had = T.times(other, place, T.entries(sort, lists))
  +all = all_taken(sort, blocks, pool, 0n, other, place)
  Equal.trans(Nat, T.times(other, place, T.entries(sort, T.strip(pool, blocks, lists))), Nat.sub(had, all), had,
    a_walk_takes_each_block_off(sort, pool, blocks, 0n, lists, other, place),
    Equal.trans(Nat, Nat.sub(had, all), Nat.sub(had, 0n), had,
      Equal.cong(Nat, Nat, x => Nat.sub(had, x), all, 0n,
        a_walk_takes_nothing_of_another_pool(sort, blocks, pool, 0n, other, place, apart)), O.nothing_taken(had)))

# The blocks after a growing one are the ones it takes and then the ones left.
law one_more_block_is_due:
  for +enough: Bool
  for +growth: L.Growth
  for +sort: T.Sort
  for +bytes: Nat
  for +block: L.Block
  for +rest: List<&2, L.Block>
  for +there: Nat
  for +from: Nat
  for +later: {T.due(sort, rest, there, 1n+from) == split(growth, sort, rest, there, 1n+from) : Nat}
  {T.due(sort, block <> rest, there, from) ==
    split(L.grown_or(enough, bytes, block <> rest, L.one_more(growth)), sort, block <> rest, there, from) : Nat}

def split(+growth: L.Growth, +sort: T.Sort, +after: List<&2, L.Block>, +there: Nat, +from: Nat) -> Nat:
  Nat.add(T.due(sort, T.first_blocks(T.took(growth), after), there, from),
    T.due(sort, T.left(growth, after), there, Nat.add(T.took(growth), from)))

def one_more_block_is_due(enough, growth, sort, bytes, block, rest, there, from, later):
  match enough growth:
    case True{} _: {==}
    case False{} L.Stuck{}: {==}
    case False{} L.Grown{+count, _, +past}:
      +one = T.one_if(Bool.and(T.is_of(sort, block), Nat.is_eq(from, there)))
      +taken = T.due(sort, T.first_blocks(count, rest), there, 1n+from)
      +kept = T.due(sort, past, there, 1n+Nat.add(count, from))
      Equal.trans(Nat, Nat.add(one, T.due(sort, rest, there, 1n+from)), Nat.add(one, Nat.add(taken, kept)),
        Nat.add(Nat.add(one, taken), kept),
        Equal.cong(Nat, Nat, x => Nat.add(one, x), T.due(sort, rest, there, 1n+from), Nat.add(taken, kept),
          Equal.trans(Nat, T.due(sort, rest, there, 1n+from),
            Nat.add(taken, T.due(sort, past, there, Nat.add(count, 1n+from))), Nat.add(taken, kept), later,
            Equal.cong(Nat, Nat, x => Nat.add(taken, T.due(sort, past, there, x)), Nat.add(count, 1n+from),
              1n+Nat.add(count, from), O.add_after(count, from)))),
        Equal.sym(Nat, Nat.add(Nat.add(one, taken), kept), Nat.add(one, Nat.add(taken, kept)),
          O.sum_associates(one, taken, kept)))

law no_more_blocks_are_due:
  for +enough: Bool
  for +sort: T.Sort
  for +bytes: Nat
  for +after: List<&2, L.Block>
  for +there: Nat
  for +from: Nat
  {T.due(sort, after, there, from) == split(L.grown_or(enough, bytes, after, L.Stuck{}), sort, after, there, from) : Nat}

def no_more_blocks_are_due(enough, sort, bytes, after, there, from):
  match enough:
    case True{}: {==}
    case False{}: {==}

law what_is_due_is_taken_or_left:
  for +header: Nat
  for +size: Nat
  for +sort: T.Sort
  for +after: List<&2, L.Block>
  for +bytes: Nat
  for +there: Nat
  for +from: Nat
  {T.due(sort, after, there, from) == split(L.grow(header, size, after, bytes), sort, after, there, from) : Nat}

def what_is_due_is_taken_or_left(header, size, sort, after, bytes, there, from):
  match after:
    case Nil{}: no_more_blocks_are_due(Nat.is_le(size, bytes), sort, bytes, Nil{}, there, from)
    case L.Used{+next} <> +rest:
      no_more_blocks_are_due(Nat.is_le(size, bytes), sort, bytes, L.Used{next} <> rest, there, from)
    case L.Free{+next} <> +rest:
      +more = Nat.add(Nat.add(bytes, header), next)
      one_more_block_is_due(Nat.is_le(size, bytes), L.grow(header, size, rest, more), sort, bytes, L.Free{next}, rest,
        there, from, what_is_due_is_taken_or_left(header, size, sort, rest, more, there, 1n+from))
    case L.Kept{+next} <> +rest:
      +more = Nat.add(Nat.add(bytes, header), next)
      one_more_block_is_due(Nat.is_le(size, bytes), L.grow(header, size, rest, more), sort, bytes, L.Kept{next}, rest,
        there, from, what_is_due_is_taken_or_left(header, size, sort, rest, more, there, 1n+from))

law growing_takes_what_is_due:
  for +growth: L.Growth
  for +sort: T.Sort
  for +pool: Nat
  for +at: Nat
  for +after: List<&2, L.Block>
  for +lists: T.Lists
  for +place: Nat
  {T.times(pool, place, T.entries(sort, T.grow_over(growth, pool, at, after, lists))) ==
    Nat.sub(T.times(pool, place, T.entries(sort, lists)),
      T.due(sort, T.first_blocks(T.took(growth), after), place, 1n+at)) : Nat}

def growing_takes_what_is_due(growth, sort, pool, at, after, lists, place):
  match growth:
    case L.Stuck{}: none_taken(T.times(pool, place, T.entries(sort, lists)))
    case L.Grown{+count, _, _}:
      +some = T.first_blocks(count, after)
      %the_walk_takes_what_is_due(sort, some, pool, 1n+at, place) : {
        T.times(pool, place, T.entries(sort, T.strip_from(pool, some, 1n+at, lists))) ==
          Nat.sub(T.times(pool, place, T.entries(sort, lists)), _) : Nat}
      a_walk_takes_each_block_off(sort, pool, some, 1n+at, lists, pool, place)

def T.a_block_that_grows_leaves_only_the_blocks_past_it_listed(header, size, bytes, sort, pool, at, after, lists, place, others,
  listed):
  +growth = L.grow(header, size, after, bytes)
  +had = T.times(pool, place, T.entries(sort, lists))
  +gone = T.due(sort, T.first_blocks(T.took(growth), after), place, 1n+at)
  +stay = T.due(sort, T.left(growth, after), place, Nat.add(T.took(growth), 1n+at))
  +all = T.due(sort, after, place, 1n+at)
  Equal.trans(Nat, T.times(pool, place, T.entries(sort, T.grow_over(growth, pool, at, after, lists))), Nat.sub(had, gone),
    Nat.add(stay, others), growing_takes_what_is_due(growth, sort, pool, at, after, lists, place),
    Equal.trans(Nat, Nat.sub(had, gone), Nat.sub(Nat.add(gone, Nat.add(stay, others)), gone), Nat.add(stay, others),
      Equal.cong(Nat, Nat, x => Nat.sub(x, gone), had, Nat.add(gone, Nat.add(stay, others)),
        Equal.trans(Nat, had, Nat.add(all, others), Nat.add(gone, Nat.add(stay, others)), listed,
          Equal.trans(Nat, Nat.add(all, others), Nat.add(Nat.add(gone, stay), others), Nat.add(gone, Nat.add(stay, others)),
            Equal.cong(Nat, Nat, x => Nat.add(x, others), all, Nat.add(gone, stay),
              what_is_due_is_taken_or_left(header, size, sort, after, bytes, place, 1n+at)),
            O.sum_associates(gone, stay, others)))),
      O.taking_back_what_was_added(gone, Nat.add(stay, others))))

def T.a_block_that_grows_leaves_the_other_pools_listed(growth, sort, pool, at, after, lists, other, place, apart):
  match growth:
    case L.Stuck{}: {==}
    case L.Grown{+count, _, _}:
      +some = T.first_blocks(count, after)
      +had = T.times(other, place, T.entries(sort, lists))
      Equal.trans(Nat, T.times(other, place, T.entries(sort, T.strip_from(pool, some, 1n+at, lists))),
        Nat.sub(had, all_taken(sort, some, pool, 1n+at, other, place)), had,
        a_walk_takes_each_block_off(sort, pool, some, 1n+at, lists, other, place),
        Equal.trans(Nat, Nat.sub(had, all_taken(sort, some, pool, 1n+at, other, place)), Nat.sub(had, 0n), had,
          Equal.cong(Nat, Nat, x => Nat.sub(had, x), all_taken(sort, some, pool, 1n+at, other, place), 0n,
            a_walk_takes_nothing_of_another_pool(sort, some, pool, 1n+at, other, place, apart)), O.nothing_taken(had)))

def one_of(yes: Bool, one: T.Lists, two: T.Lists) -> T.Lists:
  match yes:
    case True{}: one
    case False{}: two

law a_block_that_does_not_grow_takes_none:
  for +growth: L.Growth
  for +pool: Nat
  for +at: Nat
  for +after: List<&2, L.Block>
  for +lists: T.Lists
  for +no: {L.grows(growth) == False{} : Bool}
  {T.grow_over(growth, pool, at, after, lists) == lists : T.Lists}

def a_block_that_does_not_grow_takes_none(growth, pool, at, after, lists, no):
  match growth:
    case L.Stuck{}: {==}
    case L.Grown{+count, +all, +rest}:
      +then = T.strip_from(pool, T.first_blocks(count, after), 1n+at, lists)
      Equal.cong(Bool, T.Lists, x => one_of(x, then, lists), True{}, False{}, no)

def T.a_refused_resize_changes_no_list(header, size, bytes, pool, at, after, lists, refused):
  a_block_that_does_not_grow_takes_none(L.grow(header, size, after, bytes), pool, at, after, lists, refused)

def T.a_block_that_grows_leaves_what_it_must(): {==}

def T.a_pool_with_both_kinds_can_be_stripped(): {==}

def T.a_stripped_pool_leaves_what_it_must(): {==}
