import Base
import ./LAWS.bend as L
import ./HOLD.bend as H

# How a heap serves an allocation from its pools, and what its counts say. A
# pool counts its blocks in use, and a block that is lent is one of them. The
# books in HOLD.bend count the bytes in use and the empty pools. `room` is the
# one free block a pool starts as, and `most` is how many kept blocks an
# allocation joins before the heap takes a pool for it.
#
# The laws hold for every value of these and of the header, for every order in
# which kept blocks are joined, and for every choice of which freed blocks are
# kept.
#
# Not in the model are addresses, the lists that find a block, headers that
# stay in memory inside a block, and a child that fails. The child is taken to
# give every pool it is asked for. An aligned block is a lead in LAWS.bend.
type Pool is Data:
  Pool{live: Nat, blocks: List<&2, L.Block>}

type Heap is Data:
  Heap{pools: List<&2, Pool>, large: List<&2, Nat>, books: H.Books, left: Nat}

type Shape is Data:
  Shape{header: Nat, room: Nat, most: Nat, books: H.Shape}

def pools_of(heap: Heap) -> List<&2, Pool>:
  match heap:
    case Heap{pools, _, _, _}: pools

def large_of(heap: Heap) -> List<&2, Nat>:
  match heap:
    case Heap{_, large, _, _}: large

def books_of(heap: Heap) -> H.Books:
  match heap:
    case Heap{_, _, books, _}: books

def uses(blocks: List<&2, L.Block>) -> Nat:
  L.count(L.in_use(blocks))

def is_none(count: Nat) -> Bool:
  match count:
    case 0n: True{}
    case 1n+_: False{}

# An allocation takes a kept block of exactly its size, or a free block of
# `reach` bytes or more. `reach` is the least size in the class the search
# starts at, so every block it accepts is one the search can give.
type Want is Data:
  Exact{size: Nat}
  AtLeast{reach: Nat, size: Nat}

def serves(want: Want, block: L.Block) -> Bool:
  match want block:
    case Exact{size} L.Kept{bytes}: Nat.is_eq(bytes, size)
    case AtLeast{reach, _} L.Free{bytes}: Nat.is_le(reach, bytes)
    case Exact{_} L.Free{_}: False{}
    case Exact{_} L.Used{_}: False{}
    case AtLeast{_, _} L.Used{_}: False{}
    case AtLeast{_, _} L.Kept{_}: False{}

def use_block(+header: Nat, want: Want, before: List<&2, L.Block>, block: L.Block, after: List<&2, L.Block>)
  -> List<&2, L.Block>:
  match want block:
    case Exact{_} L.Kept{bytes}: L.whole(before, L.Used{bytes} <> after)
    case AtLeast{_, size} L.Free{bytes}: L.cut(header, before, size, bytes, after)
    case Exact{_} L.Free{bytes}: L.whole(before, L.Free{bytes} <> after)
    case Exact{_} L.Used{bytes}: L.whole(before, L.Used{bytes} <> after)
    case AtLeast{_, _} L.Used{bytes}: L.whole(before, L.Used{bytes} <> after)
    case AtLeast{_, _} L.Kept{bytes}: L.whole(before, L.Kept{bytes} <> after)

type Tried is Data:
  Missing{}
  Found{blocks: List<&2, L.Block>}

def found_or(yes: Bool, here: List<&2, L.Block>, onward: Tried) -> Tried:
  match yes:
    case True{}: Found{here}
    case False{}: onward

# Use the first block that serves.
def try_blocks(+header: Nat, +want: Want, after: List<&2, L.Block>, +before: List<&2, L.Block>) -> Tried:
  match after:
    case Nil{}: Missing{}
    case +block <> +rest:
      found_or(serves(want, block), use_block(header, want, before, block, rest),
        try_blocks(header, want, rest, block <> before))

def has(+want: Want, blocks: List<&2, L.Block>) -> Bool:
  match blocks:
    case Nil{}: False{}
    case block <> rest: Bool.or(serves(want, block), has(want, rest))

# Where a block was found, and whether its pool was empty until now.
type Placed is Data:
  Nowhere{}
  Into{pools: List<&2, Pool>, opened: Bool}

def ahead_of(pool: Pool, placed: Placed) -> Placed:
  match placed:
    case Nowhere{}: Nowhere{}
    case Into{rest, opened}: Into{pool <> rest, opened}

def placed_or(here: Tried, +live: Nat, blocks: List<&2, L.Block>, rest: List<&2, Pool>, onward: Placed) -> Placed:
  match here:
    case Found{changed}: Into{Pool{1n+live, changed} <> rest, is_none(live)}
    case Missing{}: ahead_of(Pool{live, blocks}, onward)

def try_pools(+header: Nat, +want: Want, pools: List<&2, Pool>) -> Placed:
  match pools:
    case Nil{}: Nowhere{}
    case Pool{live, +blocks} <> +rest:
      placed_or(try_blocks(header, want, blocks, Nil{}), live, blocks, rest, try_pools(header, want, rest))

def try_if(asked: Bool, placed: Placed) -> Placed:
  match asked:
    case True{}: placed
    case False{}: Nowhere{}

def has_in(+want: Want, pools: List<&2, Pool>) -> Bool:
  match pools:
    case Nil{}: False{}
    case Pool{_, blocks} <> rest: Bool.or(has(want, blocks), has_in(want, rest))

# A kept block to join, by its pool and its place there. A pick of anything
# else joins nothing.
type Pick is Data:
  Pick{pool: Nat, place: Nat}

def join_one(+header: Nat, pools: List<&2, Pool>, at: Nat, +place: Nat) -> List<&2, Pool>:
  match pools at:
    case Nil{} _: Nil{}
    case Pool{live, blocks} <> rest 0n: Pool{live, L.act_at(header, blocks, Nil{}, place, L.Join{})} <> rest
    case pool <> rest 1n+n: pool <> join_one(header, rest, n, place)

def join_picks(+header: Nat, picks: List<&2, Pick>, pools: List<&2, Pool>) -> List<&2, Pool>:
  match picks:
    case Nil{}: pools
    case Pick{at, place} <> rest: join_picks(header, rest, join_one(header, pools, at, place))

def join_all(+header: Nat, pools: List<&2, Pool>) -> List<&2, Pool>:
  match pools:
    case Nil{}: Nil{}
    case Pool{live, blocks} <> rest: Pool{live, L.joined(header, blocks)} <> join_all(header, rest)

def kept_in(pools: List<&2, Pool>) -> Nat:
  match pools:
    case Nil{}: 0n
    case Pool{_, blocks} <> rest: Nat.add(L.kept(blocks), kept_in(rest))

def first_of(most: Nat, picks: List<&2, Pick>) -> List<&2, Pick>:
  match most picks:
    case 0n _: Nil{}
    case 1n+_ Nil{}: Nil{}
    case 1n+n pick <> rest: pick <> first_of(n, rest)

def how_many(picks: List<&2, Pick>) -> Nat:
  match picks:
    case Nil{}: 0n
    case _ <> rest: 1n+how_many(rest)

# An allocation is served, having joined some number of kept blocks, or is
# refused. Either way it leaves a heap.
type Answer is Data:
  Served{heap: Heap, joins: Nat}
  Refused{heap: Heap}

def after(answer: Answer) -> Heap:
  match answer:
    case Served{heap, _}: heap
    case Refused{heap}: heap

def refused(answer: Answer) -> Bool:
  match answer:
    case Served{_, _}: False{}
    case Refused{_}: True{}

def joins(answer: Answer) -> Nat:
  match answer:
    case Served{_, count}: count
    case Refused{_}: 0n

def open_if(opened: Bool, +pool: Nat, books: H.Books) -> H.Books:
  match opened:
    case True{}: H.open(pool, books)
    case False{}: books

def or_else(placed: Placed, +pool: Nat, large: List<&2, Nat>, books: H.Books, left: Nat, joined: Nat, onward: Answer)
  -> Answer:
  match placed:
    case Into{pools, opened}: Served{Heap{pools, large, open_if(opened, pool, books), left}, joined}
    case Nowhere{}: onward

# Start the first empty pool again as one block that is then used.
def reuse(new: List<&2, L.Block>, pools: List<&2, Pool>) -> List<&2, Pool>:
  match pools:
    case Nil{}: Nil{}
    case Pool{0n, _} <> rest: Pool{1n, new} <> rest
    case Pool{1n+live, blocks} <> rest: Pool{1n+live, blocks} <> reuse(new, rest)

def grow_or(count: Nat, fits: Bool, +pool: Nat, new: List<&2, L.Block>, pools: List<&2, Pool>, large: List<&2, Nat>,
  books: H.Books, left: Nat, joined: Nat, onward: Answer) -> Answer:
  match count fits:
    case 1n+_ _: Served{Heap{reuse(new, pools), large, H.open(pool, books), left}, joined}
    case 0n True{}: Served{Heap{Pool{1n, new} <> pools, large, H.grow(pool, books), left}, joined}
    case 0n False{}: onward

def has_room(+pool: Nat, +books: H.Books) -> Bool:
  Nat.is_le(pool, Nat.sub(H.top(books), H.held(pool, books)))

# The last try joins every kept block.
def last_try(+header: Nat, +pool: Nat, +want: Want, +pools: List<&2, Pool>, +large: List<&2, Nat>, +books: H.Books,
  +left: Nat) -> Answer:
  or_else(try_pools(header, want, join_all(header, pools)), pool, large, books, left, kept_in(pools),
    Refused{Heap{join_all(header, pools), large, books, left}})

def join_first(+header: Nat, +pool: Nat, +want: Want, +new: List<&2, L.Block>, +some: List<&2, Pool>, +count: Nat,
  +large: List<&2, Nat>, +books: H.Books, +left: Nat) -> Answer:
  or_else(try_pools(header, want, some), pool, large, books, left, count,
    grow_or(H.empties(books), has_room(pool, books), pool, new, some, large, books, left, count,
      last_try(header, pool, want, some, large, books, left)))

# `exact` says whether the request can take a kept block. One that is too
# large for the heap to keep, or aligned past a block's own alignment, cannot.
def alloc_small(+header: Nat, +room: Nat, +most: Nat, +pool: Nat, +size: Nat, +reach: Nat, +exact: Bool,
  +picks: List<&2, Pick>, heap: Heap) -> Answer:
  match heap:
    case Heap{+pools, +large, +books, +left}:
      or_else(try_if(exact, try_pools(header, Exact{size}, pools)), pool, large, books, left, 0n,
        or_else(try_pools(header, AtLeast{reach, size}, pools), pool, large, books, left, 0n,
          join_first(header, pool, AtLeast{reach, size}, L.cut(header, Nil{}, size, room, Nil{}),
            join_picks(header, first_of(most, picks), pools), how_many(first_of(most, picks)), large, books, left)))

# The pools left once the heap has given back all but some of its empty ones.
def keep_empty(pools: List<&2, Pool>, count: Nat) -> List<&2, Pool>:
  match pools count:
    case Nil{} _: Nil{}
    case Pool{0n, _} <> rest 0n: keep_empty(rest, 0n)
    case Pool{0n, blocks} <> rest 1n+n: Pool{0n, blocks} <> keep_empty(rest, n)
    case Pool{1n+live, blocks} <> rest n: Pool{1n+live, blocks} <> keep_empty(rest, n)

def give_back(pools: List<&2, Pool>, large: List<&2, Nat>, +books: H.Books, left: Nat) -> Heap:
  Heap{keep_empty(pools, H.empties(books)), large, books, left}

def add_large(fits: Bool, +len: Nat, pools: List<&2, Pool>, large: List<&2, Nat>, books: H.Books, left: Nat) -> Answer:
  match fits:
    case True{}: Served{give_back(pools, len <> large, books, left), 0n}
    case False{}: Refused{give_back(pools, large, books, left)}

def alloc_large(+pool: Nat, +keep: Nat, +len: Nat, heap: Heap) -> Answer:
  match heap:
    case Heap{pools, large, +books, left}:
      add_large(H.rises(pool, len, books), len, pools, large, H.rise(pool, keep, len, books), left)

# A free is stopped by the check in LAWS.bend, or by a pool that counts no
# block in use. The process ends there, so the heap here stays as it was.
type Outcome is Data:
  Halted{}
  Passed{pools: List<&2, Pool>, emptied: Bool}

def freed_in(live: Nat, checked: L.Checked, rest: List<&2, Pool>) -> Outcome:
  match live checked:
    case 0n _: Halted{}
    case 1n+_ L.Stopped{}: Halted{}
    case 1n+n L.Freed{blocks}:
      +fewer = n
      Passed{Pool{fewer, blocks} <> rest, is_none(fewer)}

def past(pool: Pool, outcome: Outcome) -> Outcome:
  match outcome:
    case Halted{}: Halted{}
    case Passed{rest, emptied}: Passed{pool <> rest, emptied}

def free_in(+header: Nat, pools: List<&2, Pool>, at: Nat, +place: Nat, +keeps: Bool) -> Outcome:
  match pools at:
    case Nil{} _: Halted{}
    case Pool{live, blocks} <> rest 0n: freed_in(live, L.free_at(header, blocks, Nil{}, place, keeps), rest)
    case pool <> rest 1n+n: past(pool, free_in(header, rest, n, place, keeps))

def empty_if(emptied: Bool, +pool: Nat, +keep: Nat, books: H.Books) -> H.Books:
  match emptied:
    case True{}: H.empty(pool, keep, books)
    case False{}: books

def with_ledger(pools: List<&2, Pool>, large: List<&2, Nat>, ledger: H.Ledger) -> Heap:
  match ledger:
    case H.Ledger{books, left}: give_back(pools, large, books, left)

def finish_free(outcome: Outcome, +pool: Nat, +keep: Nat, often: Nat, pools: List<&2, Pool>, large: List<&2, Nat>,
  books: H.Books, left: Nat) -> Heap:
  match outcome:
    case Halted{}: Heap{pools, large, books, left}
    case Passed{changed, emptied}:
      with_ledger(changed, large, H.count_free(pool, keep, often, empty_if(emptied, pool, keep, books), left))

def free_small(+header: Nat, +pool: Nat, +keep: Nat, often: Nat, at: Nat, +place: Nat, +keeps: Bool, heap: Heap) -> Heap:
  match heap:
    case Heap{+pools, large, books, left}:
      finish_free(free_in(header, pools, at, place, keeps), pool, keep, often, pools, large, books, left)

def size_at(large: List<&2, Nat>, at: Nat) -> Nat:
  match large at:
    case Nil{} _: 0n
    case len <> _ 0n: len
    case _ <> rest 1n+n: size_at(rest, n)

def without(large: List<&2, Nat>, at: Nat) -> List<&2, Nat>:
  match large at:
    case Nil{} _: Nil{}
    case _ <> rest 0n: rest
    case len <> rest 1n+n: len <> without(rest, n)

def free_large(+at: Nat, heap: Heap) -> Heap:
  match heap:
    case Heap{pools, +large, books, left}: Heap{pools, without(large, at), H.fall(size_at(large, at), books), left}

# A block in use is resized where it is, or the resize is refused.
def resize_in(+header: Nat, pools: List<&2, Pool>, at: Nat, +place: Nat, +size: Nat) -> List<&2, Pool>:
  match pools at:
    case Nil{} _: Nil{}
    case Pool{live, blocks} <> rest 0n: Pool{live, L.act_at(header, blocks, Nil{}, place, L.Resize{size})} <> rest
    case pool <> rest 1n+n: pool <> resize_in(header, rest, n, place, size)

def resizes_in(+header: Nat, pools: List<&2, Pool>, at: Nat, +place: Nat, +size: Nat) -> Bool:
  match pools at:
    case Nil{} _: False{}
    case Pool{_, blocks} <> _ 0n: L.resizes(header, blocks, place, size)
    case _ <> rest 1n+n: resizes_in(header, rest, n, place, size)

def served_if(fits: Bool, heap: Heap) -> Answer:
  match fits:
    case True{}: Served{heap, 0n}
    case False{}: Refused{heap}

def resize_small(+header: Nat, +at: Nat, +place: Nat, +size: Nat, heap: Heap) -> Answer:
  match heap:
    case Heap{+pools, large, books, left}:
      served_if(resizes_in(header, pools, at, place, size),
        Heap{resize_in(header, pools, at, place, size), large, books, left})

def settle(+pool: Nat, +keep: Nat, heap: Heap) -> Heap:
  match heap:
    case Heap{pools, large, books, left}: give_back(pools, large, H.settle(pool, keep, books), left)

def trim(heap: Heap) -> Heap:
  match heap:
    case Heap{pools, large, books, left}: give_back(pools, large, H.trim(books), left)

def cap(+pool: Nat, +keep: Nat, +top: Nat, heap: Heap) -> Heap:
  match heap:
    case Heap{pools, large, books, left}: give_back(pools, large, H.cap(pool, keep, top, books), left)

type Step is Data:
  Small{size: Nat, reach: Nat, exact: Bool, picks: List<&2, Pick>}
  Large{len: Nat}
  FreeSmall{at: Nat, place: Nat, keeps: Bool}
  FreeLarge{at: Nat}
  Resize{at: Nat, place: Nat, size: Nat}
  Settle{}
  Trim{}
  Cap{top: Nat}

def take_step(+header: Nat, +room: Nat, +most: Nat, +pool: Nat, +keep: Nat, +often: Nat, change: Step, heap: Heap)
  -> Answer:
  match change:
    case Small{size, reach, exact, picks}: alloc_small(header, room, most, pool, size, reach, exact, picks, heap)
    case Large{len}: alloc_large(pool, keep, len, heap)
    case FreeSmall{at, place, keeps}: Served{free_small(header, pool, keep, often, at, place, keeps, heap), 0n}
    case FreeLarge{at}: Served{free_large(at, heap), 0n}
    case Resize{at, place, size}: resize_small(header, at, place, size, heap)
    case Settle{}: Served{settle(pool, keep, heap), 0n}
    case Trim{}: Served{trim(heap), 0n}
    case Cap{top}: Served{cap(pool, keep, top, heap), 0n}

def step(shape: Shape, change: Step, heap: Heap) -> Answer:
  match shape:
    case Shape{header, room, most, H.Shape{pool, keep, often}}:
      take_step(header, room, most, pool, keep, often, change, heap)

def run(+shape: Shape, steps: List<&2, Step>, heap: Heap) -> Heap:
  match steps:
    case Nil{}: heap
    case change <> rest: run(shape, rest, after(step(shape, change, heap)))

def start(shape: Shape, top: Nat) -> Heap:
  match shape:
    case Shape{_, _, _, H.Shape{_, _, often}}: Heap{Nil{}, Nil{}, H.Books{0n, 0n, top, 0n}, often}

def pool_of(shape: Shape) -> Nat:
  match shape:
    case Shape{_, _, _, books}: H.pool_of(books)

def keep_of(shape: Shape) -> Nat:
  match shape:
    case Shape{_, _, _, books}: H.keep_of(books)

def most_of(shape: Shape) -> Nat:
  match shape:
    case Shape{_, _, most, _}: most

def header_of(shape: Shape) -> Nat:
  match shape:
    case Shape{header, _, _, _}: header

# What the counts must say, counted from the pools themselves.
def tallied(pools: List<&2, Pool>) -> Bool:
  match pools:
    case Nil{}: True{}
    case Pool{live, blocks} <> rest: Bool.and(Nat.is_eq(live, uses(blocks)), tallied(rest))

def unused(pools: List<&2, Pool>) -> Nat:
  match pools:
    case Nil{}: 0n
    case Pool{0n, _} <> rest: 1n+unused(rest)
    case Pool{1n+_, _} <> rest: unused(rest)

def in_use(pools: List<&2, Pool>) -> Nat:
  match pools:
    case Nil{}: 0n
    case Pool{0n, _} <> rest: in_use(rest)
    case Pool{1n+_, _} <> rest: 1n+in_use(rest)

def sum(sizes: List<&2, Nat>) -> Nat:
  match sizes:
    case Nil{}: 0n
    case size <> rest: Nat.add(size, sum(rest))

def length(pools: List<&2, Pool>) -> Nat:
  match pools:
    case Nil{}: 0n
    case _ <> rest: 1n+length(rest)

law a_pool_counts_its_blocks_in_use:
  for +shape: Shape
  for +top: Nat
  for +steps: List<&2, Step>
  {tallied(pools_of(run(shape, steps, start(shape, top)))) == True{} : Bool}

law the_heap_counts_its_empty_pools:
  for +shape: Shape
  for +top: Nat
  for +steps: List<&2, Step>
  {H.empties(books_of(run(shape, steps, start(shape, top)))) == unused(pools_of(run(shape, steps, start(shape, top)))) :
    Nat}

law the_heap_counts_its_bytes_in_use:
  for +shape: Shape
  for +top: Nat
  for +steps: List<&2, Step>
  {H.used(books_of(run(shape, steps, start(shape, top)))) ==
    Nat.add(Nat.mul(in_use(pools_of(run(shape, steps, start(shape, top)))), pool_of(shape)),
      sum(large_of(run(shape, steps, start(shape, top))))) : Nat}

# The three laws of HOLD.bend hold of a heap with its blocks: the peak covers
# the bytes in use, the heap holds no more than its peak and what it may keep,
# and over its ceiling it keeps no empty pool.
law a_heap_with_its_blocks_keeps_its_bounds:
  for +shape: Shape
  for +top: Nat
  for +steps: List<&2, Step>
  {within_bounds(pool_of(shape), keep_of(shape), books_of(run(shape, steps, start(shape, top)))) == True{} : Bool}

def within_bounds(+pool: Nat, +keep: Nat, +books: H.Books) -> Bool:
  Bool.and(Nat.is_le(H.used(books), H.peak(books)),
    Bool.and(Nat.is_le(H.held(pool, books), Nat.add(H.peak(books), keep)),
      H.none_or(H.empties(books), Nat.is_le(H.held(pool, books), H.top(books)))))

# This holds from any heap at all, also one over its ceiling.
law no_step_takes_a_heap_past_its_ceiling:
  for +shape: Shape
  for +change: Step
  for +heap: Heap
  {Nat.is_le(H.held(pool_of(shape), books_of(after(step(shape, change, heap)))),
    Nat.max(H.top(books_of(heap)), H.held(pool_of(shape), books_of(heap)))) == True{} : Bool}

# Whether a request has a place: a kept block of its size, an empty pool, room
# under the ceiling for a pool, or a free block once every kept one is joined.
def has_place(shape: Shape, +size: Nat, +reach: Nat, +exact: Bool, heap: Heap) -> Bool:
  match shape heap:
    case Shape{header, _, _, H.Shape{+pool, _, _}} Heap{+pools, _, +books, _}:
      Bool.or(Bool.and(exact, has_in(Exact{size}, pools)),
        Bool.or(Bool.or(Bool.not(is_none(H.empties(books))), has_room(pool, books)),
          has_in(AtLeast{reach, size}, join_all(header, pools))))

# So a kept block costs no refusal, and nothing is refused that has a place.
# This needs no reachable state.
law a_request_is_served_when_it_has_a_place_and_only_then:
  for +shape: Shape
  for +size: Nat
  for +reach: Nat
  for +exact: Bool
  for +picks: List<&2, Pick>
  for +heap: Heap
  {refused(step(shape, Small{size, reach, exact, picks}, heap)) == Bool.not(has_place(shape, size, reach, exact, heap)) :
    Bool}

# What the heap says before an allocation. It joins its kept blocks only when
# nothing else serves, and then its pools are as the join left them.
type Said is Data:
  Said{place: Bool, heap: Heap}

def say(sure: Bool, joined: Bool, one: Heap, two: Heap) -> Said:
  match sure:
    case True{}: Said{True{}, one}
    case False{}: Said{joined, two}

def places_small(shape: Shape, +size: Nat, +reach: Nat, +exact: Bool, heap: Heap) -> Said:
  match shape heap:
    case Shape{+header, _, _, H.Shape{+pool, _, _}} Heap{+pools, +large, +books, +left}:
      say(Bool.or(Bool.and(exact, has_in(Exact{size}, pools)),
          Bool.or(has_in(AtLeast{reach, size}, pools),
            Bool.or(Bool.not(is_none(H.empties(books))), has_room(pool, books)))),
        has_in(AtLeast{reach, size}, join_all(header, pools)), Heap{pools, large, books, left},
        Heap{join_all(header, pools), large, books, left})

def said(answer: Said) -> Bool:
  match answer:
    case Said{place, _}: place

def heap_of(answer: Said) -> Heap:
  match answer:
    case Said{_, heap}: heap

# The answer is right of the heap as it was asked.
law a_heap_says_whether_it_would_serve_a_small_request:
  for +shape: Shape
  for +size: Nat
  for +reach: Nat
  for +exact: Bool
  for +picks: List<&2, Pick>
  for +heap: Heap
  {said(places_small(shape, size, reach, exact, heap)) ==
    Bool.not(refused(step(shape, Small{size, reach, exact, picks}, heap))) : Bool}

# It is still right of the heap the question left.
law a_heap_says_whether_it_serves_a_small_request:
  for +shape: Shape
  for +size: Nat
  for +reach: Nat
  for +exact: Bool
  for +picks: List<&2, Pick>
  for +heap: Heap
  {refused(step(shape, Small{size, reach, exact, picks}, heap_of(places_small(shape, size, reach, exact, heap)))) ==
    Bool.not(said(places_small(shape, size, reach, exact, heap))) : Bool}

# An owner that needs two blocks asks about the second of the heap that has
# served the first, so one place is never counted for both.
def places_both(+shape: Shape, +size: Nat, +reach: Nat, +exact: Bool, +picks: List<&2, Pick>, +next_size: Nat,
    +next_reach: Nat, +next_exact: Bool, +heap: Heap) -> Bool:
  Bool.and(said(places_small(shape, size, reach, exact, heap)),
    said(places_small(shape, next_size, next_reach, next_exact,
      after(step(shape, Small{size, reach, exact, picks}, heap)))))

law a_heap_that_places_two_requests_serves_both:
  for +shape: Shape
  for +size: Nat
  for +reach: Nat
  for +exact: Bool
  for +picks: List<&2, Pick>
  for +next_size: Nat
  for +next_reach: Nat
  for +next_exact: Bool
  for +next_picks: List<&2, Pick>
  for +heap: Heap
  {places_both(shape, size, reach, exact, picks, next_size, next_reach, next_exact, heap) ==
    Bool.and(Bool.not(refused(step(shape, Small{size, reach, exact, picks}, heap))),
      Bool.not(refused(step(shape, Small{next_size, next_reach, next_exact, next_picks},
        after(step(shape, Small{size, reach, exact, picks}, heap)))))) : Bool}

# Asking about each of the heap as it stands is not that answer. A heap with
# room for one pool has a place for either of two blocks and not for both.
law two_places_asked_of_one_heap_can_be_one_place:
  {[said(places_small(small_heap(), 7n, 7n, True{}, start(small_heap(), 12n))),
    refused(step(small_heap(), Small{7n, 7n, True{}, Nil{}},
      after(step(small_heap(), Small{7n, 7n, True{}, Nil{}}, start(small_heap(), 12n)))))] ==
   [True{}, True{}] : List<&2, Bool>}

def places_large(+pool: Nat, +len: Nat, +books: H.Books) -> Bool:
  Nat.is_le(len, Nat.add(Nat.sub(H.top(books), H.held(pool, books)), Nat.mul(H.empties(books), pool)))

# For a large request the answer adds the empty pools to the room under the
# ceiling. That is right because a heap over its ceiling keeps none, so this
# is a law of the heaps a history can reach.
law a_heap_says_whether_it_serves_a_large_request:
  for +shape: Shape
  for +top: Nat
  for +steps: List<&2, Step>
  for +len: Nat
  {refused(step(shape, Large{len}, run(shape, steps, start(shape, top)))) ==
    Bool.not(places_large(pool_of(shape), len, books_of(run(shape, steps, start(shape, top))))) : Bool}

def needs_no_pool(shape: Shape, +size: Nat, +reach: Nat, +picks: List<&2, Pick>, heap: Heap) -> Bool:
  match shape heap:
    case Shape{+header, _, +most, _} Heap{+pools, _, +books, _}:
      Bool.or(Bool.not(is_none(H.empties(books))),
        has_in(AtLeast{reach, size}, join_picks(header, first_of(most, picks), pools)))

# The heap takes no pool while it has an empty one, or while the kept blocks
# it joins first make a place.
law a_heap_takes_a_pool_only_when_it_must:
  for +shape: Shape
  for +size: Nat
  for +reach: Nat
  for +exact: Bool
  for +picks: List<&2, Pick>
  for +heap: Heap
  for +enough: {needs_no_pool(shape, size, reach, picks, heap) == True{} : Bool}
  {length(pools_of(after(step(shape, Small{size, reach, exact, picks}, heap)))) == length(pools_of(heap)) : Nat}

# An allocation joins a bounded number of blocks unless it would be refused
# without the rest, with no empty pool and no room for a new one.
law an_allocation_joins_few_blocks_unless_it_would_be_refused:
  for +shape: Shape
  for +size: Nat
  for +reach: Nat
  for +exact: Bool
  for +picks: List<&2, Pick>
  for +heap: Heap
  for +pool: {Bool.or(Bool.not(is_none(H.empties(books_of(heap)))), has_room(pool_of(shape), books_of(heap))) ==
    True{} : Bool}
  {Nat.is_le(joins(step(shape, Small{size, reach, exact, picks}, heap)), most_of(shape)) == True{} : Bool}

# LAWS.bend says when a resize in place is refused. A refused one leaves the
# whole heap as it was.
law a_refused_resize_changes_nothing:
  for +shape: Shape
  for +at: Nat
  for +place: Nat
  for +size: Nat
  for +heap: Heap
  for +no: {refused(step(shape, Resize{at, place, size}, heap)) == True{} : Bool}
  {after(step(shape, Resize{at, place, size}, heap)) == heap : Heap}

# The place of the first block that serves, and the block at a place.
def found_at(+want: Want, blocks: List<&2, L.Block>) -> Nat:
  match blocks:
    case Nil{}: 0n
    case block <> rest: H.pick(serves(want, block), 0n, 1n+found_at(want, rest))

def block_at(blocks: List<&2, L.Block>, place: Nat) -> List<&2, L.Block>:
  match blocks place:
    case Nil{} _: Nil{}
    case block <> _ 0n: [block]
    case _ <> rest 1n+n: block_at(rest, n)

def found_in(tried: Tried) -> List<&2, L.Block>:
  match tried:
    case Missing{}: Nil{}
    case Found{changed}: changed

def taken(+header: Nat, +size: Nat, blocks: List<&2, L.Block>) -> List<&2, L.Block>:
  found_in(try_blocks(header, Exact{size}, blocks, Nil{}))

# An allocation that takes a kept block takes one of exactly its size that was
# kept, and leaves it in use.
law a_block_taken_was_kept_at_its_size:
  for +size: Nat
  for +blocks: List<&2, L.Block>
  for +one: {has(Exact{size}, blocks) == True{} : Bool}
  {block_at(blocks, found_at(Exact{size}, blocks)) == [L.Kept{size}] : List<&2, L.Block>}

law a_block_taken_is_in_use:
  for +header: Nat
  for +size: Nat
  for +blocks: List<&2, L.Block>
  for +one: {has(Exact{size}, blocks) == True{} : Bool}
  {block_at(taken(header, size, blocks), found_at(Exact{size}, blocks)) == [L.Used{size}] : List<&2, L.Block>}

# So the next allocation of the size takes another block.
law no_block_is_taken_twice:
  for +header: Nat
  for +size: Nat
  for +blocks: List<&2, L.Block>
  for +one: {has(Exact{size}, blocks) == True{} : Bool}
  for +two: {has(Exact{size}, taken(header, size, blocks)) == True{} : Bool}
  {Nat.is_eq(found_at(Exact{size}, taken(header, size, blocks)), found_at(Exact{size}, blocks)) == False{} : Bool}

# One history reaches the conditions the laws above ask for. A pool of 12
# bytes holds one block of 10, a header is 1 byte, an allocation joins one
# kept block before the heap takes a pool, and the heap may keep one pool.
# Two blocks of 3 are freed and kept, and at a ceiling of 12 a request of 7 is
# served once both are joined.
def small_heap() -> Shape:
  Shape{1n, 10n, 1n, H.Shape{12n, 12n, 3n}}

law a_heap_can_reach_each_condition:
  {[run(small_heap(), [Small{3n, 3n, True{}, Nil{}}, Small{3n, 3n, True{}, Nil{}}, FreeSmall{0n, 0n, True{}}],
      start(small_heap(), 12n)),
    run(small_heap(), [Small{3n, 3n, True{}, Nil{}}, Small{3n, 3n, True{}, Nil{}}, Small{2n, 2n, True{}, Nil{}},
      FreeSmall{0n, 0n, True{}}, FreeSmall{0n, 1n, True{}}, Small{7n, 7n, True{}, [Pick{0n, 0n}]}],
      start(small_heap(), 12n))] ==
   [Heap{[Pool{1n, [L.Kept{3n}, L.Used{3n}, L.Free{2n}]}], Nil{}, H.Books{12n, 0n, 12n, 12n}, 2n},
    Heap{[Pool{2n, [L.Used{7n}, L.Used{2n}]}], Nil{}, H.Books{12n, 0n, 12n, 12n}, 1n}] : List<&2, Heap>}
