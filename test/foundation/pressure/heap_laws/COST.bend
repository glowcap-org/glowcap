import Base
import ./LAWS.bend as L

# What a block takes of the heap, and the room a Host keeps between its hard
# limit and the limit nothing passes. Every constant of the heap is a variable
# here, so the laws hold for whatever values the heap has. Numbers here have
# no top, so a sum that would pass the top of a `u64` is not in the model.

# The least multiple of `1 + less` that holds these bytes.
def round_up(bytes: Nat, +less: Nat) -> Nat:
  Nat.mul(L.class_from(bytes, less, 0n), 1n+less)

# The heap's classes. The first are `1 + less` sizes wide. A range is
# `1 + per` classes of one width, and the first width has two ranges. Each
# range after those is twice as wide as the one before. A size under `linear`
# is searched for as it is.
type Classes is Data:
  Classes{less: Nat, per: Nat, linear: Nat}

# How many classes lie below the one that holds a size. `left` is how many
# more sizes the class being counted holds, and `more` how many more classes
# have its width.
def rank_from(bytes: Nat, +less: Nat, left: Nat, more: Nat, +per: Nat) -> Nat:
  match bytes left more:
    case 0n _ _: 0n
    case 1n+b 1n+l +m: rank_from(b, less, l, m, per)
    case 1n+b 0n 1n+m: 1n+rank_from(b, less, less, m, per)
    case 1n+b 0n 0n: 1n+rank_from(b, 1n+Nat.add(less, less), 1n+Nat.add(less, less), per, per)

# One less than the width of the class that holds a size.
def width_from(bytes: Nat, +less: Nat, left: Nat, more: Nat, +per: Nat) -> Nat:
  match bytes left more:
    case 0n _ _: less
    case 1n+b 1n+l +m: width_from(b, less, l, m, per)
    case 1n+b 0n 1n+m: width_from(b, less, less, m, per)
    case 1n+b 0n 0n: width_from(b, 1n+Nat.add(less, less), 1n+Nat.add(less, less), per, per)

def rank(classes: Classes, bytes: Nat) -> Nat:
  match classes:
    case Classes{+less, +per, _}: rank_from(bytes, less, less, 1n+Nat.add(per, per), per)

def search_as(as_it_is: Bool, size: Nat, width: Nat) -> Nat:
  match as_it_is:
    case True{}: size
    case False{}: Nat.add(size, width)

# The size whose class the search for a block of `size` bytes starts at.
def search(classes: Classes, +size: Nat) -> Nat:
  match classes:
    case Classes{+less, +per, linear}:
      search_as(Nat.is_le(1n+size, linear), size, width_from(size, less, less, 1n+Nat.add(per, per), per))

# `1 + grain` is the unit of block sizes and the least block. A pool of small
# blocks is `pool` bytes and starts as one free block of `largest` behind a
# header. A request whose search is for more than that has a pool to itself,
# which starts with `lead` bytes and a header, is a multiple of `1 + page`, and
# is at least `pool`. That is a child allocator that gives whole pages. One
# that gives a power of two of pools is not in the model, and Zig checks that
# its pools are no smaller than asked and never shrink as a request grows.
type Layout is Data:
  Layout{grain: Nat, header: Nat, largest: Nat, lead: Nat, page: Nat, pool: Nat, classes: Classes}

def grain_of(layout: Layout) -> Nat:
  match layout:
    case Layout{grain, _, _, _, _, _, _}: grain

def header_of(layout: Layout) -> Nat:
  match layout:
    case Layout{_, header, _, _, _, _, _}: header

def largest_of(layout: Layout) -> Nat:
  match layout:
    case Layout{_, _, largest, _, _, _, _}: largest

def lead_of(layout: Layout) -> Nat:
  match layout:
    case Layout{_, _, _, lead, _, _, _}: lead

def page_of(layout: Layout) -> Nat:
  match layout:
    case Layout{_, _, _, _, page, _, _}: page

def pool_of(layout: Layout) -> Nat:
  match layout:
    case Layout{_, _, _, _, _, pool, _}: pool

def classes_of(layout: Layout) -> Classes:
  match layout:
    case Layout{_, _, _, _, _, _, classes}: classes

# The bytes of blocks and headers a pool of small blocks holds.
def room_of(+layout: Layout) -> Nat:
  Nat.add(header_of(layout), largest_of(layout))

def size(+bytes: Nat, +grain: Nat) -> Nat:
  Nat.max(1n+grain, round_up(bytes, grain))

def search_of(+layout: Layout, +bytes: Nat) -> Nat:
  search(classes_of(layout), size(bytes, grain_of(layout)))

def is_small(+layout: Layout, +bytes: Nat) -> Bool:
  Nat.is_le(search_of(layout, bytes), largest_of(layout))

def cost_as(small: Bool, size: Nat, +header: Nat, lead: Nat, +page: Nat, +pool: Nat) -> Nat:
  match small:
    case True{}: Nat.add(size, header)
    case False{}: Nat.max(pool, round_up(Nat.add(lead, Nat.add(size, header)), page))

def cost(+layout: Layout, +bytes: Nat) -> Nat:
  cost_as(is_small(layout, bytes), size(bytes, grain_of(layout)), header_of(layout), lead_of(layout), page_of(layout),
    pool_of(layout))

# The bytes of a free block and its header when the search is sure to give
# that block to a request.
def reach(+layout: Layout, +bytes: Nat) -> Nat:
  Nat.add(header_of(layout), search_of(layout, bytes))

# Whether the search for `search` bytes gives the free block that is, with its
# header, the `left` bytes at the end of a pool.
def gives(+layout: Layout, +search: Nat, +left: Nat) -> Bool:
  Bool.and(Nat.is_le(header_of(layout), left),
    Nat.is_le(rank(classes_of(layout), search), rank(classes_of(layout), Nat.sub(left, header_of(layout)))))

law rounding_up_loses_nothing:
  for +less: Nat
  for +bytes: Nat
  {Nat.is_le(bytes, round_up(bytes, less)) == True{} : Bool}

# A size rounded up without end would satisfy the law above. Rounding adds
# less than one width.
law rounding_up_adds_less_than_one_width:
  for +less: Nat
  for +bytes: Nat
  {Nat.is_le(round_up(bytes, less), Nat.add(bytes, less)) == True{} : Bool}

law a_block_costs_no_less_than_its_bytes:
  for +layout: Layout
  for +bytes: Nat
  {Nat.is_le(bytes, cost(layout, bytes)) == True{} : Bool}

# A larger request never costs less, also where a small block gives way to one
# with a pool to itself.
law a_larger_request_costs_no_less:
  for +layout: Layout
  for +bytes: Nat
  for +extra: Nat
  {Nat.is_le(cost(layout, bytes), cost(layout, Nat.add(bytes, extra))) == True{} : Bool}

# A free block a request reaches is given to it, in every range of classes and
# from one range to the next.
law a_free_block_within_reach_is_always_found:
  for +layout: Layout
  for +bytes: Nat
  for +left: Nat
  for +reaches: {Nat.is_le(reach(layout, bytes), left) == True{} : Bool}
  {gives(layout, search_of(layout, bytes), left) == True{} : Bool}

# This is for a block that shares a pool. A pool a large block has to itself is
# rounded up to a page, so it can cost more than the block reaches.
law a_small_block_reaches_no_less_than_its_cost:
  for +layout: Layout
  for +bytes: Nat
  for +small: {is_small(layout, bytes) == True{} : Bool}
  {Nat.is_le(cost(layout, bytes), reach(layout, bytes)) == True{} : Bool}

# The layout of the examples, with every size scaled down. A pool of 13 holds
# 12 bytes of blocks and headers, a header is 1, and a pool with one block is a
# multiple of 4. The classes are 1, 1, 2, 4, and 8 sizes wide.
def example() -> Layout:
  Layout{0n, 1n, 11n, 1n, 3n, 13n, Classes{0n, 0n, 1n}}

# What requests for 0, 3, 8, and 11 bytes cost and reach. The last two have a
# pool each.
law each_kind_of_block_has_a_cost:
  {[cost(example(), 0n), cost(example(), 3n), cost(example(), 8n), cost(example(), 11n)] == [2n, 4n, 13n, 16n] :
    List<&2, Nat>}

# A free block of 3 bytes holds a request for 3, and the search passes it over.
# It takes the one of 4 that the request reaches.
law a_block_that_fits_can_be_passed_over:
  {[gives(example(), search_of(example(), 3n), 4n), gives(example(), search_of(example(), 3n), 5n)] ==
    [False{}, True{}] : List<&2, Bool>}

# The room a Host keeps for two frames and one head, each by the bytes asked
# for.
def band_as(alone: Bool, together: Bool, +pool: Nat, +each: Nat) -> Nat:
  match alone together:
    case True{} _: Nat.add(Nat.add(each, each), pool)
    case False{} True{}: pool
    case False{} False{}: Nat.add(Nat.add(pool, pool), pool)

def together(+layout: Layout, +frame: Nat, +head: Nat) -> Bool:
  Nat.is_le(Nat.add(Nat.add(reach(layout, frame), reach(layout, frame)), reach(layout, head)), room_of(layout))

def band(+layout: Layout, +frame: Nat, +head: Nat) -> Nat:
  band_as(Nat.is_le(1n+pool_of(layout), cost(layout, frame)), together(layout, frame, head), pool_of(layout),
    cost(layout, frame))

# Placing blocks one at a time in a heap with no free block. `rooms` is, for
# each pool taken for these blocks, the bytes of its one free block and that
# block's header. A block goes in the first pool whose free block the search
# gives it, and leaves its cost less there.
type Fit is Data:
  Full{}
  Fits{rooms: List<&2, Nat>}

def fit_behind(room: Nat, fit: Fit) -> Fit:
  match fit:
    case Full{}: Full{}
    case Fits{rooms}: Fits{room <> rooms}

def fit_or(fits: Bool, here: List<&2, Nat>, room: Nat, onward: Fit) -> Fit:
  match fits:
    case True{}: Fits{here}
    case False{}: fit_behind(room, onward)

def fit_in(rooms: List<&2, Nat>, +layout: Layout, +bytes: Nat) -> Fit:
  match rooms:
    case Nil{}: Full{}
    case +left <> +rest:
      fit_or(gives(layout, search_of(layout, bytes), left), Nat.sub(left, cost(layout, bytes)) <> rest, left,
        fit_in(rest, layout, bytes))

# What one block takes from the child: nothing, a pool, or its own bytes when
# no pool of small blocks can hold it.
def takes(small: Bool, fit: Fit, pool: Nat, bytes: Nat) -> Nat:
  match small fit:
    case False{} _: bytes
    case True{} Full{}: pool
    case True{} Fits{_}: 0n

def rooms_left(small: Bool, fit: Fit, rooms: List<&2, Nat>, room: Nat, bytes: Nat) -> List<&2, Nat>:
  match small fit:
    case False{} _: rooms
    case True{} Full{}: Nat.sub(room, bytes) <> rooms
    case True{} Fits{changed}: changed

def place(blocks: List<&2, Nat>, +rooms: List<&2, Nat>, +layout: Layout) -> Nat:
  match blocks:
    case Nil{}: 0n
    case +bytes <> rest:
      +small = is_small(layout, bytes)
      +fit = fit_in(rooms, layout, bytes)
      Nat.add(takes(small, fit, pool_of(layout), cost(layout, bytes)),
        place(rest, rooms_left(small, fit, rooms, room_of(layout), cost(layout, bytes)), layout))

# The two frames are alike, so where the head comes is the whole order.
type Order is Data:
  HeadFirst{}
  HeadBetween{}
  HeadLast{}

def blocks(order: Order, +frame: Nat, +head: Nat) -> List<&2, Nat>:
  match order:
    case HeadFirst{}: [head, frame, frame]
    case HeadBetween{}: [frame, head, frame]
    case HeadLast{}: [frame, frame, head]

# These laws are for every frame cap. A pool is longer than the room in it, and
# the head is a small block.
law the_band_holds_the_pools_of_two_frames_and_a_head:
  for +order: Order
  for +layout: Layout
  for +frame: Nat
  for +head: Nat
  for +inside: {Nat.is_le(1n+room_of(layout), pool_of(layout)) == True{} : Bool}
  for +small: {is_small(layout, head) == True{} : Bool}
  {Nat.is_le(place(blocks(order, frame, head), Nil{}, layout), band(layout, frame, head)) == True{} : Bool}

law the_band_holds_the_count_of_two_frames_and_a_head:
  for +layout: Layout
  for +frame: Nat
  for +head: Nat
  for +inside: {Nat.is_le(1n+room_of(layout), pool_of(layout)) == True{} : Bool}
  for +small: {is_small(layout, head) == True{} : Bool}
  {Nat.is_le(Nat.add(Nat.add(cost(layout, frame), cost(layout, frame)), cost(layout, head)), band(layout, frame, head)) ==
    True{} : Bool}

# A band larger than any need would satisfy the laws above. When one pool holds
# what all three blocks reach, the band is what they take, in any order.
law the_band_is_one_pool_when_one_pool_holds_all_three:
  for +order: Order
  for +layout: Layout
  for +frame: Nat
  for +head: Nat
  for +inside: {Nat.is_le(1n+room_of(layout), pool_of(layout)) == True{} : Bool}
  for +shared: {together(layout, frame, head) == True{} : Bool}
  {band(layout, frame, head) == place(blocks(order, frame, head), Nil{}, layout) : Nat}

law the_band_never_drops_as_the_frame_cap_grows:
  for +layout: Layout
  for +frame: Nat
  for +extra: Nat
  for +head: Nat
  {Nat.is_le(band(layout, frame, head), band(layout, Nat.add(frame, extra), head)) == True{} : Bool}

# Frames of 1 share a pool with a head of 3. Frames of 7 need a pool each and
# the head a third. Frames of 11 have a pool to themselves. Each band is what
# is taken.
law each_band_is_reached:
  {[band(example(), 1n, 3n), place([3n, 1n, 1n], Nil{}, example()), band(example(), 7n, 3n),
    place([7n, 7n, 3n], Nil{}, example()), band(example(), 11n, 3n), place([11n, 3n, 11n], Nil{}, example())] ==
   [13n, 13n, 39n, 39n, 45n, 45n] : List<&2, Nat>}

# Two frames of 3 and a head of 3 cost exactly the 12 bytes one pool holds.
# With the head first the search passes over what is left for the second frame,
# so they take two pools, and the band is not one.
law three_blocks_that_fit_exactly_can_take_two_pools:
  {[Nat.add(Nat.add(cost(example(), 3n), cost(example(), 3n)), cost(example(), 3n)), room_of(example()),
    place([3n, 3n, 3n], Nil{}, example()), band(example(), 3n, 3n)] == [12n, 12n, 26n, 39n] : List<&2, Nat>}

# smallReachPast searches for a whole block behind a lead that can
# stand on its own. The alignment and payload are whole units. The
# least lead need not be, as on a machine with 32-bit pointers.
def aligned_reach(payload: Nat, alignment: Nat, least: Nat, grain: Nat) -> Nat:
  Nat.add(Nat.add(payload, alignment), round_up(least, grain))

law a_split_can_leave_a_whole_lead:
  for +payload: Nat
  for +alignment: Nat
  for +least: Nat
  for +grain: Nat
  {Nat.is_le(Nat.add(Nat.add(payload, alignment), least), aligned_reach(payload, alignment, least, grain)) == True{} : Bool}

law lead_rounding_costs_less_than_one_unit:
  for +payload: Nat
  for +alignment: Nat
  for +least: Nat
  for +grain: Nat
  {Nat.is_le(aligned_reach(payload, alignment, least, grain), Nat.add(Nat.add(payload, alignment), Nat.add(least, grain))) == True{} : Bool}

# The 32-bit layout needs two units for a 24-byte lead at every payload.
law the_short_header_still_takes_two_units_of_lead:
  for +payload: Nat
  for +alignment: Nat
  {aligned_reach(payload, alignment, 24n, 15n) == Nat.add(Nat.add(payload, alignment), 32n) : Nat}

# Outside the one-pool case, each is at least a pool and includes any
# rounding of the reply. The owned copy includes its head before rounding.
# A page allocator that doubles a pool can make it cost more than a bare
# frame and a separate pool for the head.
def separate_band(+each: Nat, pool: Nat, copy: Nat) -> Nat:
  Nat.add(each, Nat.max(Nat.add(each, pool), copy))

law the_band_also_holds_the_copy_rounded_with_its_head:
  for +each: Nat
  for +pool: Nat
  for +copy: Nat
  {Nat.is_le(Nat.add(each, copy), separate_band(each, pool, copy)) == True{} : Bool}

law the_copy_budget_preserves_the_room_for_a_separate_head:
  for +each: Nat
  for +pool: Nat
  for +copy: Nat
  {Nat.is_le(Nat.add(each, Nat.add(each, pool)), separate_band(each, pool, copy)) == True{} : Bool}
