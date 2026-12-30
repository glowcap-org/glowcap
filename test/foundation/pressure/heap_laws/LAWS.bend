import Base

# A pool of small blocks as a list, first block first. Every size is in bytes
# after the block's header. Numbers here have no top, and the laws hold for
# every header size. Addresses, alignment, free lists, and tags are not in the
# model. The Zig tests own those.
type Block is Data:
  Free{size: Nat}
  Used{size: Nat}

def size(block: Block) -> Nat:
  match block:
    case Free{bytes}: bytes
    case Used{bytes}: bytes

# A place in a pool is the blocks before it, nearest first, and the blocks
# after it. This puts the earlier blocks back in front of the later ones.
def whole(before: List<&2, Block>, after: List<&2, Block>) -> List<&2, Block>:
  match before:
    case Nil{}: after
    case block <> rest: whole(rest, block <> after)

# Every byte of a pool is in a header or in the block after it.
def total(+header: Nat, pool: List<&2, Block>) -> Nat:
  match pool:
    case Nil{}: 0n
    case block <> rest: Nat.add(Nat.add(header, size(block)), total(header, rest))

def starts_free(pool: List<&2, Block>) -> Nat:
  match pool:
    case Nil{}: 0n
    case Free{_} <> _: 1n
    case Used{_} <> _: 0n

# How many times a free block is followed by another free block.
def touching(pool: List<&2, Block>) -> Nat:
  match pool:
    case Nil{}: 0n
    case Used{_} <> rest: touching(rest)
    case Free{_} <> +rest: Nat.add(starts_free(rest), touching(rest))

# The sizes of the blocks in use, in order.
def in_use(pool: List<&2, Block>) -> List<&2, Nat>:
  match pool:
    case Nil{}: Nil{}
    case Free{_} <> rest: in_use(rest)
    case Used{bytes} <> rest: bytes <> in_use(rest)

def count(sizes: List<&2, Nat>) -> Nat:
  match sizes:
    case Nil{}: 0n
    case _ <> rest: 1n+count(rest)

# A free block takes in the block after it when that one is free, and with it
# the header between them.
def join_next(+header: Nat, +bytes: Nat, after: List<&2, Block>) -> List<&2, Block>:
  match after:
    case Nil{}: Free{bytes} <> Nil{}
    case Free{next} <> rest: Free{Nat.add(Nat.add(bytes, header), next)} <> rest
    case Used{next} <> rest: Free{bytes} <> Used{next} <> rest

# The block before the freed one takes it in when that one is free.
def join_before(+header: Nat, before: List<&2, Block>, freed: List<&2, Block>) -> List<&2, Block>:
  match before:
    case Nil{}: freed
    case Free{earlier} <> rest: whole(rest, join_next(header, earlier, freed))
    case Used{earlier} <> rest: whole(rest, Used{earlier} <> freed)

# Freeing looks only at the block after and the block before.
def release(+header: Nat, before: List<&2, Block>, bytes: Nat, after: List<&2, Block>) -> List<&2, Block>:
  join_before(header, before, join_next(header, bytes, after))

# What is left of a size after a need is taken from it.
type Room is Data:
  Short{}
  Left{rest: Nat}

def room(need: Nat, bytes: Nat) -> Room:
  match need bytes:
    case 0n all: Left{all}
    case 1n+_ 0n: Short{}
    case 1n+n 1n+b: room(n, b)

def cut_to(spare: Room, +header: Nat, before: List<&2, Block>, kept: Nat, bytes: Nat, after: List<&2, Block>)
  -> List<&2, Block>:
  match spare:
    case Short{}: whole(before, Used{bytes} <> after)
    case Left{rest}: release(header, Used{kept} <> before, rest, after)

# Use a block for `kept` bytes and free the rest of it as a block of its own.
# A block with no room for another header is used whole. The heap also uses a
# block whole when the rest would be very small. That is a cut that asks for
# the block's whole size, so these laws hold wherever the heap draws that line.
def cut(+header: Nat, before: List<&2, Block>, +kept: Nat, +bytes: Nat, after: List<&2, Block>) -> List<&2, Block>:
  cut_to(room(Nat.add(kept, header), bytes), header, before, kept, bytes, after)

def lead_to(spare: Room, before: List<&2, Block>, ahead: Nat, bytes: Nat, after: List<&2, Block>) -> List<&2, Block>:
  match spare:
    case Short{}: whole(before, Free{bytes} <> after)
    case Left{rest}: whole(before, Free{ahead} <> Used{rest} <> after)

# An aligned block starts part of the way into a free one, and the bytes
# ahead of it stay free.
def lead(+header: Nat, before: List<&2, Block>, +ahead: Nat, +bytes: Nat, after: List<&2, Block>) -> List<&2, Block>:
  lead_to(room(Nat.add(ahead, header), bytes), before, ahead, bytes, after)

# A used block that grows in place takes in a free block after it.
def widen(+header: Nat, bytes: Nat, after: List<&2, Block>) -> List<&2, Block>:
  match after:
    case Nil{}: Used{bytes} <> Nil{}
    case Free{next} <> rest: Used{Nat.add(Nat.add(bytes, header), next)} <> rest
    case Used{next} <> rest: Used{bytes} <> Used{next} <> rest

type Act is Data:
  Cut{kept: Nat}
  Lead{ahead: Nat}
  Widen{}

# A cut of a free block allocates it, and a cut of a used block shrinks it.
def act_on(+header: Nat, before: List<&2, Block>, act: Act, block: Block, after: List<&2, Block>)
  -> List<&2, Block>:
  match act block:
    case Cut{kept} Free{bytes}: cut(header, before, kept, bytes, after)
    case Cut{kept} Used{bytes}: cut(header, before, kept, bytes, after)
    case Lead{ahead} Free{bytes}: lead(header, before, ahead, bytes, after)
    case Lead{_} Used{bytes}: whole(before, Used{bytes} <> after)
    case Widen{} Free{bytes}: whole(before, Free{bytes} <> after)
    case Widen{} Used{bytes}: whole(before, widen(header, bytes, after))

# Act on the block at a place. A place past the end changes nothing.
def act_at(+header: Nat, after: List<&2, Block>, before: List<&2, Block>, at: Nat, act: Act) -> List<&2, Block>:
  match after at:
    case Nil{} _: whole(before, Nil{})
    case block <> rest 0n: act_on(header, before, act, block, rest)
    case block <> rest 1n+n: act_at(header, rest, block <> before, n, act)

def unless_last(later: Nat, here: List<&2, Block>, onward: List<&2, Block>) -> List<&2, Block>:
  match later:
    case 0n: here
    case 1n+_: onward

# Free the used block that has `pick` used blocks before it, or the last used
# block when there are not that many. A pool with none in use is unchanged.
def free_pick(+header: Nat, after: List<&2, Block>, +before: List<&2, Block>, pick: Nat) -> List<&2, Block>:
  match after pick:
    case Nil{} _: whole(before, Nil{})
    case Free{bytes} <> rest 0n: free_pick(header, rest, Free{bytes} <> before, 0n)
    case Free{bytes} <> rest 1n+n: free_pick(header, rest, Free{bytes} <> before, 1n+n)
    case Used{bytes} <> rest 0n: release(header, before, bytes, rest)
    case Used{+bytes} <> +rest 1n+n:
      unless_last(count(in_use(rest)), release(header, before, bytes, rest),
        free_pick(header, rest, Used{bytes} <> before, n))

type Step is Data:
  At{place: Nat, act: Act}
  Release{pick: Nat}

def step(+header: Nat, change: Step, pool: List<&2, Block>) -> List<&2, Block>:
  match change:
    case At{place, act}: act_at(header, pool, Nil{}, place, act)
    case Release{pick}: free_pick(header, pool, Nil{}, pick)

def run(+header: Nat, steps: List<&2, Step>, pool: List<&2, Block>) -> List<&2, Block>:
  match steps:
    case Nil{}: pool
    case change <> rest: run(header, rest, step(header, change, pool))

# Free one used block for each pick, in the order the picks name.
def drain(+header: Nat, picks: List<&2, Nat>, pool: List<&2, Block>) -> List<&2, Block>:
  match picks:
    case Nil{}: pool
    case pick <> rest: drain(header, rest, free_pick(header, pool, Nil{}, pick))

# A pool the heap has just taken is one free block.
def fresh(bytes: Nat) -> List<&2, Block>:
  Free{bytes} <> Nil{}

law freeing_a_block_keeps_every_byte:
  for +header: Nat
  for +before: List<&2, Block>
  for +bytes: Nat
  for +after: List<&2, Block>
  {total(header, release(header, before, bytes, after)) ==
    total(header, whole(before, Used{bytes} <> after)) : Nat}

law cutting_a_block_keeps_every_byte:
  for +header: Nat
  for +before: List<&2, Block>
  for +kept: Nat
  for +bytes: Nat
  for +after: List<&2, Block>
  {total(header, cut(header, before, kept, bytes, after)) ==
    total(header, whole(before, Used{bytes} <> after)) : Nat}

law every_history_keeps_every_byte:
  for +header: Nat
  for +steps: List<&2, Step>
  for +pool: List<&2, Block>
  {total(header, run(header, steps, pool)) == total(header, pool) : Nat}

# Keeping every byte would allow a free that moves bytes between other blocks,
# or that does nothing. The other used blocks keep their sizes and their order,
# and the freed one is gone.
law freeing_a_block_changes_no_other_used_block:
  for +header: Nat
  for +before: List<&2, Block>
  for +bytes: Nat
  for +after: List<&2, Block>
  {in_use(release(header, before, bytes, after)) == in_use(whole(before, after)) : List<&2, Nat>}

# A block with room for the request and one more header is used for exactly the
# bytes requested.
law a_cut_uses_exactly_what_was_asked:
  for +header: Nat
  for +before: List<&2, Block>
  for +kept: Nat
  for +rest: Nat
  for +after: List<&2, Block>
  {in_use(cut(header, before, kept, Nat.add(Nat.add(kept, header), rest), after)) ==
    in_use(whole(before, Used{kept} <> after)) : List<&2, Nat>}

# This holds in every pool, so a pool with no two free neighbors still has
# none after a free.
law freeing_a_block_adds_no_free_neighbors:
  for +header: Nat
  for +before: List<&2, Block>
  for +bytes: Nat
  for +after: List<&2, Block>
  {touching(release(header, before, bytes, after)) == touching(whole(before, Used{bytes} <> after)) : Nat}

law no_history_leaves_two_free_neighbors:
  for +header: Nat
  for +steps: List<&2, Step>
  for +pool: List<&2, Block>
  for apart: {touching(pool) == 0n : Nat}
  {touching(run(header, steps, pool)) == 0n : Nat}

# The heap does not look for a free block after what it cuts off a free one.
# There is none, so looking would change nothing.
law what_is_cut_off_a_free_block_has_no_free_block_after_it:
  for +header: Nat
  for +before: List<&2, Block>
  for +bytes: Nat
  for +rest: Nat
  for +after: List<&2, Block>
  for apart: {touching(whole(before, Free{bytes} <> after)) == 0n : Nat}
  {join_next(header, rest, after) == Free{rest} <> after : List<&2, Block>}

# After any history, freeing the blocks still in use, in any order, leaves
# the one free block the pool began as, so the pool can go back. A header is
# at least one byte here.
law a_pool_with_every_block_freed_is_the_pool_it_began_as:
  for +header: Nat
  for +bytes: Nat
  for +steps: List<&2, Step>
  for +picks: List<&2, Nat>
  for every: {count(in_use(run(1n+header, steps, fresh(bytes)))) == count(picks) : Nat}
  {drain(1n+header, picks, run(1n+header, steps, fresh(bytes))) == fresh(bytes) : List<&2, Block>}

# Two blocks come out of one pool, and either order of freeing them restores it.
law a_pool_serves_two_blocks_and_comes_back:
  {[run(2n, [At{0n, Cut{3n}}, At{1n, Cut{4n}}], fresh(20n)),
    drain(2n, [0n, 0n], run(2n, [At{0n, Cut{3n}}, At{1n, Cut{4n}}], fresh(20n))),
    drain(2n, [1n, 0n], run(2n, [At{0n, Cut{3n}}, At{1n, Cut{4n}}], fresh(20n)))] ==
   [[Used{3n}, Used{4n}, Free{9n}], fresh(20n), fresh(20n)] : List<&2, List<&2, Block>>}

# The class of a size when each class is `1 + less` sizes wide. `left` is how
# many more sizes the class being counted holds.
def class_from(bytes: Nat, +less: Nat, left: Nat) -> Nat:
  match bytes left:
    case 0n _: 0n
    case 1n+b 0n: 1n+class_from(b, less, less)
    case 1n+b 1n+l: class_from(b, less, l)

def class(bytes: Nat, +less: Nat) -> Nat:
  class_from(bytes, less, less)

# The heap's classes have one width between two powers of two, and the width
# doubles at each power. These laws are for one width, whatever it is, so they
# cover the classes inside each range. They do not cover the step from one
# range to the next. A width of one is the case with no rounding.
law every_block_in_the_class_searched_or_above_is_large_enough:
  for +less: Nat
  for +request: Nat
  for +block: Nat
  for found: {Nat.is_le(class(Nat.add(request, less), less), class(block, less)) == True{} : Bool}
  {Nat.is_le(request, block) == True{} : Bool}

# A search that finds nothing would satisfy the law above. Every block at least
# as large as the rounded request is in a class the search looks in.
law a_block_of_the_rounded_size_or_more_is_found:
  for +less: Nat
  for +request: Nat
  for +extra: Nat
  {Nat.is_le(class(Nat.add(request, less), less), class(Nat.add(Nat.add(request, less), extra), less)) ==
    True{} : Bool}
