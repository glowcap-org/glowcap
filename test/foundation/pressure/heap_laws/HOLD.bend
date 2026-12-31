import Base

# What a heap holds, and when it gives pools back. `used` is the bytes of the
# pools with a block in use and of the large blocks, `empties` counts the
# pools with none in use, `top` is the ceiling, and `peak` is the recent peak.
# What the heap holds is the bytes in use and the empty pools together.
#
# `pool` is the length of a pool of small blocks, `keep` the bytes of empty
# pools a heap may keep past its peak, and the peak falls by a pool at every
# free number `1n+often`. The laws hold for every value of the three, so they
# hold for the heap's own.
#
# Numbers here have no top. The blocks inside the pools are in SERVE.bend. The
# bytes a large block gains in a resize are a rise of that many bytes, and the
# bytes it gives back are a fall.
type Shape is Data:
  Shape{pool: Nat, keep: Nat, often: Nat}

type Books is Data:
  Books{used: Nat, empties: Nat, top: Nat, peak: Nat}

def used(books: Books) -> Nat:
  match books:
    case Books{bytes, _, _, _}: bytes

def empties(books: Books) -> Nat:
  match books:
    case Books{_, count, _, _}: count

def top(books: Books) -> Nat:
  match books:
    case Books{_, _, bytes, _}: bytes

def peak(books: Books) -> Nat:
  match books:
    case Books{_, _, _, bytes}: bytes

def pool_of(shape: Shape) -> Nat:
  match shape:
    case Shape{pool, _, _}: pool

def keep_of(shape: Shape) -> Nat:
  match shape:
    case Shape{_, keep, _}: keep

def often_of(shape: Shape) -> Nat:
  match shape:
    case Shape{_, _, often}: often

def with(+pool: Nat, bytes: Nat, count: Nat) -> Nat:
  Nat.add(bytes, Nat.mul(count, pool))

def held(+pool: Nat, books: Books) -> Nat:
  match books:
    case Books{bytes, count, _, _}: with(pool, bytes, count)

# The bytes in use, as the heap works them out from what it holds.
def holding(+pool: Nat, +books: Books) -> Nat:
  Nat.sub(held(pool, books), Nat.mul(empties(books), pool))

# Whether a heap may hold this much.
def may_hold(+bytes: Nat, top: Nat, peak: Nat, keep: Nat) -> Bool:
  Bool.and(Nat.is_le(bytes, top), Nat.is_le(bytes, Nat.add(peak, keep)))

def pick(first: Bool, one: Nat, two: Nat) -> Nat:
  match first:
    case True{}: one
    case False{}: two

# The empty pools left once the heap has given back what it may not hold.
def shed(+pool: Nat, +keep: Nat, count: Nat, +bytes: Nat, +most: Nat, +high: Nat) -> Nat:
  match count:
    case 0n: 0n
    case 1n+n:
      +fewer = n
      pick(may_hold(with(pool, bytes, 1n+fewer), most, high, keep), 1n+fewer,
        shed(pool, keep, fewer, bytes, most, high))

def shed_books(+pool: Nat, +keep: Nat, +bytes: Nat, count: Nat, +most: Nat, +high: Nat) -> Books:
  Books{bytes, shed(pool, keep, count, bytes, most, high), most, high}

# The empty pools left once `more` bytes fit under the ceiling, or none.
def room_for(+pool: Nat, count: Nat, +bytes: Nat, +most: Nat, +more: Nat) -> Nat:
  match count:
    case 0n: 0n
    case 1n+n:
      +fewer = n
      pick(Nat.is_le(more, Nat.sub(most, with(pool, bytes, 1n+fewer))), 1n+fewer,
        room_for(pool, fewer, bytes, most, more))

# A pool with no block in use gets one.
def open(+pool: Nat, books: Books) -> Books:
  match books:
    case Books{bytes, 0n, most, high}: Books{bytes, 0n, most, high}
    case Books{+bytes, 1n+count, most, high}:
      Books{Nat.add(bytes, pool), count, most, Nat.max(high, Nat.add(bytes, pool))}

def grow_if(fits: Bool, +pool: Nat, +bytes: Nat, most: Nat, high: Nat) -> Books:
  match fits:
    case True{}: Books{Nat.add(bytes, pool), 0n, most, Nat.max(high, Nat.add(bytes, pool))}
    case False{}: Books{bytes, 0n, most, high}

# Take a pool from the child and use a block of it. A heap with an empty pool
# uses that one.
def grow(+pool: Nat, books: Books) -> Books:
  match books:
    case Books{bytes, 1n+count, most, high}: open(pool, Books{bytes, 1n+count, most, high})
    case Books{+bytes, 0n, +most, high}: grow_if(Nat.is_le(pool, Nat.sub(most, bytes)), pool, bytes, most, high)

def shed_unless(under: Bool, +pool: Nat, +keep: Nat, bytes: Nat, count: Nat, most: Nat, high: Nat) -> Books:
  match under:
    case True{}: Books{bytes, count, most, high}
    case False{}: shed_books(pool, keep, bytes, count, most, high)

def empty_if(is_open: Bool, +pool: Nat, +keep: Nat, +bytes: Nat, +count: Nat, +most: Nat, high: Nat) -> Books:
  match is_open:
    case False{}: Books{bytes, count, most, high}
    case True{}:
      shed_unless(Nat.is_le(with(pool, Nat.sub(bytes, pool), 1n+count), most), pool, keep, Nat.sub(bytes, pool),
        1n+count, most, high)

# The last block in use of a pool is freed. With no pool in use there is no
# such block.
def empty(+pool: Nat, +keep: Nat, books: Books) -> Books:
  match books:
    case Books{+bytes, count, most, high}: empty_if(Nat.is_le(pool, bytes), pool, keep, bytes, count, most, high)

def rise_if(fits: Bool, +pool: Nat, +keep: Nat, +more: Nat, +bytes: Nat, count: Nat, most: Nat, high: Nat) -> Books:
  match fits:
    case True{}:
      shed_books(pool, keep, Nat.add(bytes, more), count, most, Nat.max(high, Nat.add(bytes, more)))
    case False{}: Books{bytes, count, most, high}

def rise_in(+pool: Nat, +keep: Nat, +more: Nat, +bytes: Nat, +count: Nat, +most: Nat, high: Nat) -> Books:
  rise_if(Nat.is_le(more, Nat.sub(most, with(pool, bytes, count))), pool, keep, more, bytes, count, most, high)

def unless_refused(fits: Bool, risen: Books, books: Books) -> Books:
  match fits:
    case True{}: risen
    case False{}: books

# Take a large block. Empty pools go back until it fits. A block that fits
# with none of them is refused, and the heap gives nothing back for it.
def rise(+pool: Nat, +keep: Nat, +more: Nat, books: Books) -> Books:
  match books:
    case Books{+bytes, +count, +most, +high}:
      unless_refused(Nat.is_le(more, Nat.sub(most, with(pool, bytes, room_for(pool, count, bytes, most, more)))),
        rise_in(pool, keep, more, bytes, room_for(pool, count, bytes, most, more), most, high),
        Books{bytes, count, most, high})

def rises(+pool: Nat, +more: Nat, books: Books) -> Bool:
  match books:
    case Books{+bytes, count, +most, _}:
      Nat.is_le(more, Nat.sub(most, with(pool, bytes, room_for(pool, count, bytes, most, more))))

# A refused block leaves the heap as it was.
law a_refused_large_block_changes_nothing:
  for +pool: Nat
  for +keep: Nat
  for +more: Nat
  for +books: Books
  {unless_refused(rises(pool, more, books), books, rise(pool, keep, more, books)) == books : Books}

def fall(less: Nat, books: Books) -> Books:
  match books:
    case Books{bytes, count, most, high}: Books{Nat.sub(bytes, less), count, most, high}

def settle(+pool: Nat, +keep: Nat, books: Books) -> Books:
  match books:
    case Books{+bytes, count, most, _}: shed_books(pool, keep, bytes, count, most, bytes)

def trim(books: Books) -> Books:
  match books:
    case Books{+bytes, _, most, _}: Books{bytes, 0n, most, bytes}

def cap(+pool: Nat, +keep: Nat, most: Nat, books: Books) -> Books:
  match books:
    case Books{bytes, count, _, high}: shed_books(pool, keep, bytes, count, most, high)

# The peak falls by a pool, and never below the bytes in use.
def lower(+pool: Nat, +keep: Nat, books: Books) -> Books:
  match books:
    case Books{+bytes, count, most, high}:
      shed_books(pool, keep, bytes, count, most, Nat.max(Nat.sub(high, pool), bytes))

type Act is Data:
  Open{}
  Grow{}
  Empty{}
  Rise{more: Nat}
  Fall{less: Nat}
  Settle{}
  Trim{}
  Cap{most: Nat}

def act_on(+pool: Nat, +keep: Nat, act: Act, books: Books) -> Books:
  match act:
    case Open{}: open(pool, books)
    case Grow{}: grow(pool, books)
    case Empty{}: empty(pool, keep, books)
    case Rise{more}: rise(pool, keep, more, books)
    case Fall{less}: fall(less, books)
    case Settle{}: settle(pool, keep, books)
    case Trim{}: trim(books)
    case Cap{most}: cap(pool, keep, most, books)

# The books and the frees left before the peak falls next.
type Ledger is Data:
  Ledger{books: Books, left: Nat}

def books_of(ledger: Ledger) -> Books:
  match ledger:
    case Ledger{books, _}: books

def left_of(ledger: Ledger) -> Nat:
  match ledger:
    case Ledger{_, left}: left

# Count one free of a small block.
def count_free(+pool: Nat, +keep: Nat, often: Nat, books: Books, left: Nat) -> Ledger:
  match left:
    case 0n: Ledger{lower(pool, keep, books), often}
    case 1n+n: Ledger{books, n}

type Move is Data:
  Do{act: Act}
  Free{}

def move(shape: Shape, move: Move, ledger: Ledger) -> Ledger:
  match shape move ledger:
    case Shape{pool, keep, _} Do{act} Ledger{books, left}: Ledger{act_on(pool, keep, act, books), left}
    case Shape{pool, keep, often} Free{} Ledger{books, left}: count_free(pool, keep, often, books, left)

def run(+shape: Shape, moves: List<&2, Move>, ledger: Ledger) -> Ledger:
  match moves:
    case Nil{}: ledger
    case one <> rest: run(shape, rest, move(shape, one, ledger))

def start(shape: Shape, most: Nat) -> Ledger:
  Ledger{Books{0n, 0n, most, 0n}, often_of(shape)}

law the_peak_is_no_less_than_the_bytes_in_use:
  for +shape: Shape
  for +most: Nat
  for +moves: List<&2, Move>
  {Nat.is_le(used(books_of(run(shape, moves, start(shape, most)))), peak(books_of(run(shape, moves, start(shape, most))))) ==
    True{} : Bool}

# This holds after every move, so after every free, large block, settle and
# change of the ceiling.
law a_heap_holds_no_more_than_its_peak_and_what_it_may_keep:
  for +shape: Shape
  for +most: Nat
  for +moves: List<&2, Move>
  {Nat.is_le(held(pool_of(shape), books_of(run(shape, moves, start(shape, most)))),
    Nat.add(peak(books_of(run(shape, moves, start(shape, most)))), keep_of(shape))) == True{} : Bool}

def none_or(count: Nat, fits: Bool) -> Bool:
  match count:
    case 0n: True{}
    case 1n+_: fits

law a_heap_over_its_ceiling_keeps_no_empty_pool:
  for +shape: Shape
  for +most: Nat
  for +moves: List<&2, Move>
  {none_or(empties(books_of(run(shape, moves, start(shape, most)))),
    Nat.is_le(held(pool_of(shape), books_of(run(shape, moves, start(shape, most)))),
      top(books_of(run(shape, moves, start(shape, most)))))) == True{} : Bool}

# This holds from any books at all, also of a heap over its ceiling.
law no_act_takes_a_heap_past_its_ceiling:
  for +pool: Nat
  for +keep: Nat
  for +act: Act
  for +books: Books
  {Nat.is_le(held(pool, act_on(pool, keep, act, books)), Nat.max(top(books), held(pool, books))) == True{} : Bool}

# Whether every ceiling a history sets is at or under a limit.
def sets_within(+limit: Nat, move: Move) -> Bool:
  match move:
    case Do{Cap{most}}: Nat.is_le(most, limit)
    case _: True{}

def caps_within(+limit: Nat, moves: List<&2, Move>) -> Bool:
  match moves:
    case Nil{}: True{}
    case one <> rest: Bool.and(sets_within(limit, one), caps_within(limit, rest))

law a_heap_stays_under_the_most_its_ceiling_was:
  for +shape: Shape
  for +limit: Nat
  for +moves: List<&2, Move>
  for +ledger: Ledger
  for +under: {Nat.is_le(top(books_of(ledger)), limit) == True{} : Bool}
  for +fits: {Nat.is_le(held(pool_of(shape), books_of(ledger)), limit) == True{} : Bool}
  for +caps: {caps_within(limit, moves) == True{} : Bool}
  {Nat.is_le(held(pool_of(shape), books_of(run(shape, moves, ledger))), limit) == True{} : Bool}

# A heap that gave every pool back at once would satisfy the laws above. It
# gives back no more than it must: with one more empty pool than it is left
# with, it would hold what it may not.
law a_heap_gives_back_no_more_than_it_must:
  for +pool: Nat
  for +keep: Nat
  for +count: Nat
  for +bytes: Nat
  for +most: Nat
  for +high: Nat
  {Bool.or(Nat.is_eq(shed(pool, keep, count, bytes, most, high), count),
    Bool.not(may_hold(with(pool, bytes, 1n+shed(pool, keep, count, bytes, most, high)), most, high, keep))) ==
    True{} : Bool}

law a_settled_heap_holds_no_more_than_it_uses_and_may_keep:
  for +pool: Nat
  for +keep: Nat
  for +books: Books
  {Nat.is_le(held(pool, settle(pool, keep, books)), Nat.add(used(books), keep)) == True{} : Bool}

law a_trimmed_heap_holds_what_it_uses:
  for +pool: Nat
  for +books: Books
  {held(pool, trim(books)) == used(books) : Nat}

law holding_is_the_bytes_in_use:
  for +pool: Nat
  for +books: Books
  {holding(pool, books) == used(books) : Nat}

# Whether the bytes in use stay at or under a level through a history.
def stays_low(+shape: Shape, +level: Nat, moves: List<&2, Move>, +ledger: Ledger) -> Bool:
  match moves:
    case Nil{}: True{}
    case +one <> rest:
      Bool.and(Nat.is_le(used(books_of(move(shape, one, ledger))), level),
        stays_low(shape, level, rest, move(shape, one, ledger)))

def frees(moves: List<&2, Move>) -> Nat:
  match moves:
    case Nil{}: 0n
    case Do{_} <> rest: frees(rest)
    case Free{} <> rest: 1n+frees(rest)

# How often the peak falls in some number of frees.
def falls(+often: Nat, count: Nat, left: Nat) -> Nat:
  match count left:
    case 0n _: 0n
    case 1n+n 0n: 1n+falls(often, n, often)
    case 1n+n 1n+fewer: falls(often, n, fewer)

# Use that fell for good gives its pools back. Once the peak has fallen as
# often as it is pools above the level, the heap holds no more than the level
# and what it may keep. The heap can start as any history leaves it.
law use_that_stays_low_gives_the_pools_back:
  for +shape: Shape
  for +most: Nat
  for +earlier: List<&2, Move>
  for +level: Nat
  for +moves: List<&2, Move>
  for +low: {stays_low(shape, level, moves, run(shape, earlier, start(shape, most))) == True{} : Bool}
  for +enough: {Nat.is_le(peak(books_of(run(shape, earlier, start(shape, most)))),
    Nat.add(level, Nat.mul(falls(often_of(shape), frees(moves), left_of(run(shape, earlier, start(shape, most)))),
      pool_of(shape)))) == True{} : Bool}
  {Nat.is_le(held(pool_of(shape), books_of(run(shape, moves, run(shape, earlier, start(shape, most))))),
    Nat.add(level, keep_of(shape))) == True{} : Bool}

def times(count: Nat, +each: Nat) -> Nat:
  match count:
    case 0n: 0n
    case 1n+n: Nat.add(1n+each, times(n, each))

# The peak falls once when the frees left run out, and once more for every
# `1n+often` frees after that.
law the_peak_falls_once_in_so_many_frees:
  for +often: Nat
  for +left: Nat
  for +count: Nat
  {falls(often, Nat.add(1n+left, times(count, often)), left) == 1n+count : Nat}

# One history reaches the conditions the laws above ask for. Pools are 2
# bytes, a heap may keep one past its peak, and the peak falls at every second
# free. Four pools fill and empty, and the peak holds them. Two frees later the
# peak has fallen by one and all four stay, and at the next fall one goes back.
# Settling leaves one, and a ceiling of 1 leaves none.
law a_heap_can_reach_each_condition:
  {let_go(Shape{2n, 2n, 1n}, 20n) ==
    [Books{0n, 4n, 20n, 8n}, Books{0n, 4n, 20n, 6n}, Books{0n, 3n, 20n, 4n}, Books{0n, 1n, 20n, 0n},
      Books{0n, 0n, 1n, 8n}] : List<&2, Books>}

def let_go(+shape: Shape, +most: Nat) -> List<&2, Books>:
  +full = run(shape, [Do{Grow{}}, Do{Grow{}}, Do{Grow{}}, Do{Grow{}}, Do{Empty{}}, Do{Empty{}}, Do{Empty{}}, Do{Empty{}}],
    start(shape, most))
  [books_of(full), books_of(run(shape, [Free{}, Free{}], full)),
    books_of(run(shape, [Free{}, Free{}, Free{}, Free{}], full)), books_of(run(shape, [Do{Settle{}}], full)),
    books_of(run(shape, [Do{Cap{1n}}], full))]

# The numbers the heap has, with its pool as the unit. Seventeen pools are
# taken and emptied, and settling leaves the sixteen it may keep.
law the_numbers_the_heap_has_are_in_range:
  {empties(settle(1n, 16n, Books{0n, 17n, 40n, 17n})) == 16n : Nat}
