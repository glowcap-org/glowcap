import Base
import ./LAWS.bend as L

# The heap lists its free blocks and its kept blocks, so an allocation finds
# one without a walk. An entry names a block by its pool and its place there.
# Before a pool goes back, or starts again as one block, the heap walks its
# blocks and takes each off its list. A block that grows in place takes the
# blocks it grows over off theirs.
#
# The order of a list and its classes are not in the model. The Zig tests own
# those, and the links inside each entry.
type Entry is Data:
  Entry{pool: Nat, place: Nat}

type Lists is Data:
  Lists{free: List<&2, Entry>, kept: List<&2, Entry>}

type Sort is Data:
  OfFree{}
  OfKept{}

def entries(sort: Sort, lists: Lists) -> List<&2, Entry>:
  match sort lists:
    case OfFree{} Lists{free, _}: free
    case OfKept{} Lists{_, kept}: kept

def is_of(sort: Sort, block: L.Block) -> Bool:
  match sort block:
    case OfFree{} L.Free{_}: True{}
    case OfKept{} L.Kept{_}: True{}
    case OfFree{} _: False{}
    case OfKept{} _: False{}

def one_if(yes: Bool) -> Nat:
  match yes:
    case True{}: 1n
    case False{}: 0n

def names(entry: Entry, +pool: Nat, +place: Nat) -> Bool:
  match entry:
    case Entry{one, two}: Bool.and(Nat.is_eq(one, pool), Nat.is_eq(two, place))

# How often a list names a block.
def times(+pool: Nat, +place: Nat, list: List<&2, Entry>) -> Nat:
  match list:
    case Nil{}: 0n
    case entry <> rest: Nat.add(one_if(names(entry, pool, place)), times(pool, place, rest))

def rest_or(found: Bool, rest: List<&2, Entry>, onward: List<&2, Entry>) -> List<&2, Entry>:
  match found:
    case True{}: rest
    case False{}: onward

# Take one entry for a block off a list.
def unlink(+pool: Nat, +place: Nat, list: List<&2, Entry>) -> List<&2, Entry>:
  match list:
    case Nil{}: Nil{}
    case +entry <> +rest: rest_or(names(entry, pool, place), rest, entry <> unlink(pool, place, rest))

# A block in use is on no list. The heap strips no pool that has one.
def strip_one(+pool: Nat, +place: Nat, block: L.Block, lists: Lists) -> Lists:
  match block lists:
    case L.Free{_} Lists{free, kept}: Lists{unlink(pool, place, free), kept}
    case L.Kept{_} Lists{free, kept}: Lists{free, unlink(pool, place, kept)}
    case L.Used{_} Lists{free, kept}: Lists{free, kept}

def strip_from(+pool: Nat, blocks: List<&2, L.Block>, +place: Nat, lists: Lists) -> Lists:
  match blocks:
    case Nil{}: lists
    case block <> rest: strip_from(pool, rest, 1n+place, strip_one(pool, place, block, lists))

def strip(+pool: Nat, blocks: List<&2, L.Block>, lists: Lists) -> Lists:
  strip_from(pool, blocks, 0n, lists)

def first_blocks(count: Nat, blocks: List<&2, L.Block>) -> List<&2, L.Block>:
  match count blocks:
    case 0n _: Nil{}
    case 1n+_ Nil{}: Nil{}
    case 1n+n block <> rest: block <> first_blocks(n, rest)

# The lists once the block at a place has taken the blocks it grows over. An
# entry still names a block by the place it had before. What the block gives
# back is listed as any freed block is, which is not in this model.
def grow_over(growth: L.Growth, +pool: Nat, +place: Nat, after: List<&2, L.Block>, lists: Lists) -> Lists:
  match growth:
    case L.Stuck{}: lists
    case L.Grown{took, _, _}: strip_from(pool, first_blocks(took, after), 1n+place, lists)

def took(growth: L.Growth) -> Nat:
  match growth:
    case L.Stuck{}: 0n
    case L.Grown{count, _, _}: count

def left(growth: L.Growth, after: List<&2, L.Block>) -> List<&2, L.Block>:
  match growth:
    case L.Stuck{}: after
    case L.Grown{_, _, rest}: rest

# What a list must say of a block of a pool: one entry for a block of its
# kind, and none for another block or for a place past the last.
def due(+sort: Sort, blocks: List<&2, L.Block>, +place: Nat, +from: Nat) -> Nat:
  match blocks:
    case Nil{}: 0n
    case block <> rest:
      Nat.add(one_if(Bool.and(is_of(sort, block), Nat.is_eq(from, place))), due(sort, rest, place, 1n+from))

# A pool leaves no entry behind. Were one left, a later allocation could be
# given memory the heap no longer has.
law a_stripped_pool_leaves_no_entry:
  for +sort: Sort
  for +pool: Nat
  for +blocks: List<&2, L.Block>
  for +lists: Lists
  for +place: Nat
  for +listed: {times(pool, place, entries(sort, lists)) == due(sort, blocks, place, 0n) : Nat}
  {times(pool, place, entries(sort, strip(pool, blocks, lists))) == 0n : Nat}

# A heap that emptied its lists would satisfy the law above.
law a_stripped_pool_leaves_the_other_pools_listed:
  for +sort: Sort
  for +pool: Nat
  for +blocks: List<&2, L.Block>
  for +lists: Lists
  for +other: Nat
  for +place: Nat
  for +apart: {Nat.is_eq(pool, other) == False{} : Bool}
  {times(other, place, entries(sort, strip(pool, blocks, lists))) == times(other, place, entries(sort, lists)) : Nat}

# The lists named each block after the growing one, and `others` is what they
# say of the blocks before it. Afterward they name each block it did not take,
# and none that it took.
law a_block_that_grows_leaves_only_the_blocks_past_it_listed:
  for +header: Nat
  for +size: Nat
  for +bytes: Nat
  for +sort: Sort
  for +pool: Nat
  for +at: Nat
  for +after: List<&2, L.Block>
  for +lists: Lists
  for +place: Nat
  for +others: Nat
  for +listed: {times(pool, place, entries(sort, lists)) == Nat.add(due(sort, after, place, 1n+at), others) : Nat}
  {times(pool, place, entries(sort, grow_over(L.grow(header, size, after, bytes), pool, at, after, lists))) ==
    Nat.add(due(sort, left(L.grow(header, size, after, bytes), after), place,
      Nat.add(took(L.grow(header, size, after, bytes)), 1n+at)), others) : Nat}

law a_block_that_grows_leaves_the_other_pools_listed:
  for +growth: L.Growth
  for +sort: Sort
  for +pool: Nat
  for +at: Nat
  for +after: List<&2, L.Block>
  for +lists: Lists
  for +other: Nat
  for +place: Nat
  for +apart: {Nat.is_eq(pool, other) == False{} : Bool}
  {times(other, place, entries(sort, grow_over(growth, pool, at, after, lists))) ==
    times(other, place, entries(sort, lists)) : Nat}

law a_refused_resize_changes_no_list:
  for +header: Nat
  for +size: Nat
  for +bytes: Nat
  for +pool: Nat
  for +at: Nat
  for +after: List<&2, L.Block>
  for +lists: Lists
  for +refused: {L.grows(L.grow(header, size, after, bytes)) == False{} : Bool}
  {grow_over(L.grow(header, size, after, bytes), pool, at, after, lists) == lists : Lists}

# A block grows over a kept block and a free one and leaves the next kept one.
law a_block_that_grows_leaves_what_it_must:
  {grow_over(L.grow(2n, 10n, [L.Kept{4n}, L.Free{5n}, L.Kept{1n}], 3n), 1n, 0n, [L.Kept{4n}, L.Free{5n}, L.Kept{1n}],
    Lists{[Entry{1n, 2n}], [Entry{1n, 3n}, Entry{1n, 1n}]}) == Lists{Nil{}, [Entry{1n, 3n}]} : Lists}

# Pool 1 has a free block and a kept one, and pool 2 a kept one.
law a_pool_with_both_kinds_can_be_stripped:
  {[times(1n, 0n, [Entry{1n, 0n}]), due(OfFree{}, [L.Free{4n}, L.Kept{3n}], 0n, 0n),
    times(1n, 1n, [Entry{2n, 0n}, Entry{1n, 1n}]), due(OfKept{}, [L.Free{4n}, L.Kept{3n}], 1n, 0n)] ==
    [1n, 1n, 1n, 1n] : List<&2, Nat>}

law a_stripped_pool_leaves_what_it_must:
  {strip(1n, [L.Free{4n}, L.Kept{3n}], Lists{[Entry{1n, 0n}], [Entry{2n, 0n}, Entry{1n, 1n}]}) ==
    Lists{Nil{}, [Entry{2n, 0n}]} : Lists}
