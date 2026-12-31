import Base

# A pool of small blocks as a list, first block first. Every size is in bytes
# after the block's header. Numbers here have no top, and the laws hold for
# every header size. COST.bend bounds the lead for an aligned block.
# Zig checks addresses, pointer alignment, free lists and tags.
#
# A freed block can be kept as it is for the next allocation of its size. A
# kept block is neither free nor in use until it is used again or joined.
#
# SERVE.bend has the laws of how a heap of many pools serves an allocation,
# HOLD.bend of what it holds under a ceiling, LISTS.bend of the lists of its
# free and kept blocks, and COST.bend of what a block costs.
type Block is Data:
  Free{size: Nat}
  Used{size: Nat}
  Kept{size: Nat}

def size(block: Block) -> Nat:
  match block:
    case Free{bytes}: bytes
    case Used{bytes}: bytes
    case Kept{bytes}: bytes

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
    case Kept{_} <> _: 0n

# How many times a free block is followed by another free block.
def touching(pool: List<&2, Block>) -> Nat:
  match pool:
    case Nil{}: 0n
    case Used{_} <> rest: touching(rest)
    case Kept{_} <> rest: touching(rest)
    case Free{_} <> +rest: Nat.add(starts_free(rest), touching(rest))

# The sizes of the blocks in use, in order.
def in_use(pool: List<&2, Block>) -> List<&2, Nat>:
  match pool:
    case Nil{}: Nil{}
    case Free{_} <> rest: in_use(rest)
    case Kept{_} <> rest: in_use(rest)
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
    case Kept{next} <> rest: Free{bytes} <> Kept{next} <> rest

# The block before the freed one takes it in when that one is free.
def join_before(+header: Nat, before: List<&2, Block>, freed: List<&2, Block>) -> List<&2, Block>:
  match before:
    case Nil{}: freed
    case Free{earlier} <> rest: whole(rest, join_next(header, earlier, freed))
    case Used{earlier} <> rest: whole(rest, Used{earlier} <> freed)
    case Kept{earlier} <> rest: whole(rest, Kept{earlier} <> freed)

# Freeing looks only at the block after and the block before.
def release(+header: Nat, before: List<&2, Block>, bytes: Nat, after: List<&2, Block>) -> List<&2, Block>:
  join_before(header, before, join_next(header, bytes, after))

# The blocks the heap keeps.
def kept(pool: List<&2, Block>) -> Nat:
  match pool:
    case Nil{}: 0n
    case Free{_} <> rest: kept(rest)
    case Used{_} <> rest: kept(rest)
    case Kept{_} <> rest: 1n+kept(rest)

# A pool with every kept block freed and joined to its free neighbors.
def joined(+header: Nat, pool: List<&2, Block>) -> List<&2, Block>:
  match pool:
    case Nil{}: Nil{}
    case Free{bytes} <> rest: join_next(header, bytes, joined(header, rest))
    case Used{bytes} <> rest: Used{bytes} <> joined(header, rest)
    case Kept{bytes} <> rest: join_next(header, bytes, joined(header, rest))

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

# What a used block finds after it when it grows in place. It takes the blocks
# that are free or kept, with their headers, until it has `size` bytes. A block
# that already has them takes none. One that meets a used block or the end of
# the pool before it has them does not grow.
type Growth is Data:
  Stuck{}
  Grown{took: Nat, bytes: Nat, rest: List<&2, Block>}

def grown_or(enough: Bool, bytes: Nat, after: List<&2, Block>, onward: Growth) -> Growth:
  match enough:
    case True{}: Grown{0n, bytes, after}
    case False{}: onward

def one_more(growth: Growth) -> Growth:
  match growth:
    case Stuck{}: Stuck{}
    case Grown{took, bytes, rest}: Grown{1n+took, bytes, rest}

def grow(+header: Nat, +size: Nat, after: List<&2, Block>, +bytes: Nat) -> Growth:
  match after:
    case Nil{}: grown_or(Nat.is_le(size, bytes), bytes, Nil{}, Stuck{})
    case Used{next} <> rest: grown_or(Nat.is_le(size, bytes), bytes, Used{next} <> rest, Stuck{})
    case Free{+next} <> +rest:
      grown_or(Nat.is_le(size, bytes), bytes, Free{next} <> rest,
        one_more(grow(header, size, rest, Nat.add(Nat.add(bytes, header), next))))
    case Kept{+next} <> +rest:
      grown_or(Nat.is_le(size, bytes), bytes, Kept{next} <> rest,
        one_more(grow(header, size, rest, Nat.add(Nat.add(bytes, header), next))))

def grows(growth: Growth) -> Bool:
  match growth:
    case Stuck{}: False{}
    case Grown{_, _, _}: True{}

# The block gives back what it has past the size asked for. One that does not
# grow stays as it was, with every block after it.
def resize_to(growth: Growth, +header: Nat, before: List<&2, Block>, +size: Nat, bytes: Nat, after: List<&2, Block>)
  -> List<&2, Block>:
  match growth:
    case Stuck{}: whole(before, Used{bytes} <> after)
    case Grown{_, all, rest}: cut(header, before, size, all, rest)

type Act is Data:
  Cut{kept: Nat}
  Lead{ahead: Nat}
  Resize{size: Nat}
  Keep{}
  Reuse{}
  Join{}

# A cut of a free block allocates it, and a cut of a used block shrinks it. The
# heap leaves a very small rest on a block it resizes, which is a resize that
# asks for those bytes too. An act on a block it is not for changes nothing.
def act_on(+header: Nat, before: List<&2, Block>, act: Act, block: Block, +after: List<&2, Block>)
  -> List<&2, Block>:
  match act block:
    case Cut{kept} Free{bytes}: cut(header, before, kept, bytes, after)
    case Cut{kept} Used{bytes}: cut(header, before, kept, bytes, after)
    case Cut{_} Kept{bytes}: whole(before, Kept{bytes} <> after)
    case Lead{ahead} Free{bytes}: lead(header, before, ahead, bytes, after)
    case Lead{_} Used{bytes}: whole(before, Used{bytes} <> after)
    case Lead{_} Kept{bytes}: whole(before, Kept{bytes} <> after)
    case Resize{_} Free{bytes}: whole(before, Free{bytes} <> after)
    case Resize{+size} Used{+bytes}: resize_to(grow(header, size, after, bytes), header, before, size, bytes, after)
    case Resize{_} Kept{bytes}: whole(before, Kept{bytes} <> after)
    case Keep{} Free{bytes}: whole(before, Free{bytes} <> after)
    case Keep{} Used{bytes}: whole(before, Kept{bytes} <> after)
    case Keep{} Kept{bytes}: whole(before, Kept{bytes} <> after)
    case Reuse{} Free{bytes}: whole(before, Free{bytes} <> after)
    case Reuse{} Used{bytes}: whole(before, Used{bytes} <> after)
    case Reuse{} Kept{bytes}: whole(before, Used{bytes} <> after)
    case Join{} Free{bytes}: whole(before, Free{bytes} <> after)
    case Join{} Used{bytes}: whole(before, Used{bytes} <> after)
    case Join{} Kept{bytes}: release(header, before, bytes, after)

# Act on the block at a place. A place past the end changes nothing.
def act_at(+header: Nat, after: List<&2, Block>, before: List<&2, Block>, at: Nat, act: Act) -> List<&2, Block>:
  match after at:
    case Nil{} _: whole(before, Nil{})
    case block <> rest 0n: act_on(header, before, act, block, rest)
    case block <> rest 1n+n: act_at(header, rest, block <> before, n, act)

# Whether the block at a place can be resized where it is. Only a block in use
# can. The heap also refuses a size too large for a pool, before it looks.
def resizes(+header: Nat, pool: List<&2, Block>, at: Nat, +size: Nat) -> Bool:
  match pool at:
    case Nil{} _: False{}
    case Used{bytes} <> rest 0n: grows(grow(header, size, rest, bytes))
    case Free{_} <> _ 0n: False{}
    case Kept{_} <> _ 0n: False{}
    case _ <> rest 1n+n: resizes(header, rest, n, size)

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
    case Kept{bytes} <> rest 0n: free_pick(header, rest, Kept{bytes} <> before, 0n)
    case Kept{bytes} <> rest 1n+n: free_pick(header, rest, Kept{bytes} <> before, 1n+n)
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

# What the check at a free finds at a place. Only a block in use passes, and
# is then kept or freed. Anything else stops the heap.
type Checked is Data:
  Stopped{}
  Freed{pool: List<&2, Block>}

def free_as(keeps: Bool, +header: Nat, before: List<&2, Block>, bytes: Nat, after: List<&2, Block>)
  -> List<&2, Block>:
  match keeps:
    case True{}: whole(before, Kept{bytes} <> after)
    case False{}: release(header, before, bytes, after)

def free_block(+header: Nat, before: List<&2, Block>, block: Block, after: List<&2, Block>, keeps: Bool) -> Checked:
  match block:
    case Free{_}: Stopped{}
    case Kept{_}: Stopped{}
    case Used{bytes}: Freed{free_as(keeps, header, before, bytes, after)}

def free_at(+header: Nat, after: List<&2, Block>, before: List<&2, Block>, at: Nat, keeps: Bool) -> Checked:
  match after at:
    case Nil{} _: Stopped{}
    case block <> rest 0n: free_block(header, before, block, rest, keeps)
    case block <> rest 1n+n: free_at(header, rest, block <> before, n, keeps)

def free_again(+header: Nat, first: Checked, at: Nat, keeps: Bool) -> Checked:
  match first:
    case Stopped{}: Stopped{}
    case Freed{pool}: free_at(header, pool, Nil{}, at, keeps)

def length(blocks: List<&2, Block>) -> Nat:
  match blocks:
    case Nil{}: 0n
    case _ <> rest: 1n+length(rest)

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

# Joining the kept blocks moves no byte, leaves every block in use as it is,
# and leaves nothing kept and no two free neighbors.
law joining_keeps_every_byte:
  for +header: Nat
  for +pool: List<&2, Block>
  {total(header, joined(header, pool)) == total(header, pool) : Nat}

law joining_changes_no_block_in_use:
  for +header: Nat
  for +pool: List<&2, Block>
  {in_use(joined(header, pool)) == in_use(pool) : List<&2, Nat>}

law joining_leaves_nothing_kept:
  for +header: Nat
  for +pool: List<&2, Block>
  {kept(joined(header, pool)) == 0n : Nat}

law joining_leaves_no_free_neighbors:
  for +header: Nat
  for +pool: List<&2, Block>
  {touching(joined(header, pool)) == 0n : Nat}

# The heap frees its kept blocks one at a time, in the order of its lists.
# Whichever goes first, the pool ends the same.
law joining_one_block_first_ends_the_same:
  for +header: Nat
  for +before: List<&2, Block>
  for +bytes: Nat
  for +after: List<&2, Block>
  {joined(header, release(header, before, bytes, after)) == joined(header, whole(before, Kept{bytes} <> after)) :
    List<&2, Block>}

law joining_with_nothing_kept_changes_nothing:
  for +header: Nat
  for +pool: List<&2, Block>
  for none: {kept(pool) == 0n : Nat}
  for apart: {touching(pool) == 0n : Nat}
  {joined(header, pool) == pool : List<&2, Block>}

# The bytes in the free and kept blocks at the start of a pool, with their
# headers, up to the first block in use.
def unused(+header: Nat, pool: List<&2, Block>) -> Nat:
  match pool:
    case Nil{}: 0n
    case Used{_} <> _: 0n
    case Free{bytes} <> rest: Nat.add(Nat.add(header, bytes), unused(header, rest))
    case Kept{bytes} <> rest: Nat.add(Nat.add(header, bytes), unused(header, rest))

# A block is resized in place exactly when it and the free and kept blocks
# right after it hold the size, however those are mixed.
law a_block_is_resized_in_place_when_there_is_room_and_only_then:
  for +header: Nat
  for +before: List<&2, Block>
  for +bytes: Nat
  for +after: List<&2, Block>
  for +size: Nat
  {resizes(header, whole(before, Used{bytes} <> after), length(before), size) ==
    Nat.is_le(size, Nat.add(bytes, unused(header, after))) : Bool}

# So a kept block costs no refusal. The answer is the one the block would get
# with every kept block after it freed and joined.
law a_kept_block_costs_no_resize:
  for +header: Nat
  for +before: List<&2, Block>
  for +bytes: Nat
  for +after: List<&2, Block>
  for +size: Nat
  {resizes(header, whole(before, Used{bytes} <> after), length(before), size) ==
    resizes(header, whole(before, Used{bytes} <> joined(header, after)), length(before), size) : Bool}

# A refused resize leaves every block as it was. LISTS.bend has the same of
# the lists.
law a_refused_resize_changes_no_block:
  for +header: Nat
  for +pool: List<&2, Block>
  for +at: Nat
  for +size: Nat
  for +refused: {resizes(header, pool, at, size) == False{} : Bool}
  {act_at(header, pool, Nil{}, at, Resize{size}) == pool : List<&2, Block>}

def used_size(pool: List<&2, Block>, at: Nat) -> Nat:
  match pool at:
    case Nil{} _: 0n
    case Used{bytes} <> _ 0n: bytes
    case Free{_} <> _ 0n: 0n
    case Kept{_} <> _ 0n: 0n
    case _ <> rest 1n+n: used_size(rest, n)

def without(pool: List<&2, Block>, at: Nat) -> List<&2, Block>:
  match pool at:
    case Nil{} _: Nil{}
    case _ <> rest 0n: rest
    case block <> rest 1n+n: block <> without(rest, n)

# A resized block is in use at its place with the size asked for, and with no
# more than a header past it. Every other block in use is as it was.
law a_resized_block_has_the_size_asked_for:
  for +header: Nat
  for +before: List<&2, Block>
  for +bytes: Nat
  for +after: List<&2, Block>
  for +size: Nat
  for +fits: {resizes(header, whole(before, Used{bytes} <> after), length(before), size) == True{} : Bool}
  {within(size, header, used_size(act_at(header, whole(before, Used{bytes} <> after), Nil{}, length(before), Resize{size}),
    length(before))) == True{} : Bool}

def within(+size: Nat, header: Nat, +bytes: Nat) -> Bool:
  Bool.and(Nat.is_le(size, bytes), Nat.is_le(bytes, Nat.add(size, header)))

law a_resize_changes_no_other_block_in_use:
  for +header: Nat
  for +before: List<&2, Block>
  for +bytes: Nat
  for +after: List<&2, Block>
  for +size: Nat
  {in_use(without(act_at(header, whole(before, Used{bytes} <> after), Nil{}, length(before), Resize{size}),
    length(before))) == in_use(whole(before, after)) : List<&2, Nat>}

# With a header of 2 bytes, a block of 3 has a kept block of 4 and a free one
# of 5 after it, 16 bytes in all. It grows to 9 over the first, to 10 over both
# with 4 bytes given back, and not to 17.
law a_block_grows_over_kept_and_free_blocks:
  {[run(2n, [At{0n, Resize{9n}}], [Used{3n}, Kept{4n}, Free{5n}, Used{1n}]),
    run(2n, [At{0n, Resize{10n}}], [Used{3n}, Kept{4n}, Free{5n}, Used{1n}]),
    run(2n, [At{0n, Resize{17n}}], [Used{3n}, Kept{4n}, Free{5n}, Used{1n}])] ==
   [[Used{9n}, Free{5n}, Used{1n}], [Used{10n}, Free{4n}, Used{1n}], [Used{3n}, Kept{4n}, Free{5n}, Used{1n}]] :
    List<&2, List<&2, Block>>}

# The block at a place is freed once. It passes the check, and a second free
# there stops, whether the second would keep the block or not.
law a_block_in_use_can_be_kept:
  for +header: Nat
  for +before: List<&2, Block>
  for +bytes: Nat
  for +after: List<&2, Block>
  {free_at(header, whole(before, Used{bytes} <> after), Nil{}, length(before), True{}) ==
    Freed{whole(before, Kept{bytes} <> after)} : Checked}

law a_kept_block_freed_again_is_refused:
  for +header: Nat
  for +before: List<&2, Block>
  for +bytes: Nat
  for +after: List<&2, Block>
  for +keeps: Bool
  {free_again(header, free_at(header, whole(before, Used{bytes} <> after), Nil{}, length(before), True{}),
    length(before), keeps) == Stopped{} : Checked}

# Keeping a block and using it again is the pool as it was.
law a_kept_block_used_again_is_the_block_it_was:
  for +header: Nat
  for +before: List<&2, Block>
  for +bytes: Nat
  for +after: List<&2, Block>
  {run(header, [At{length(before), Keep{}}, At{length(before), Reuse{}}], whole(before, Used{bytes} <> after)) ==
    whole(before, Used{bytes} <> after) : List<&2, Block>}

# After any history, freeing the blocks still in use, in any order, and then
# joining the kept ones leaves the one free block the pool began as, so the
# pool can go back. A header is at least one byte here.
law a_pool_with_every_block_freed_is_the_pool_it_began_as:
  for +header: Nat
  for +bytes: Nat
  for +steps: List<&2, Step>
  for +picks: List<&2, Nat>
  for every: {count(in_use(run(1n+header, steps, fresh(bytes)))) == count(picks) : Nat}
  {joined(1n+header, drain(1n+header, picks, run(1n+header, steps, fresh(bytes)))) == fresh(bytes) : List<&2, Block>}

# Two blocks come out of one pool, and either order of freeing them restores it.
law a_pool_serves_two_blocks_and_comes_back:
  {[run(2n, [At{0n, Cut{3n}}, At{1n, Cut{4n}}], fresh(20n)),
    drain(2n, [0n, 0n], run(2n, [At{0n, Cut{3n}}, At{1n, Cut{4n}}], fresh(20n))),
    drain(2n, [1n, 0n], run(2n, [At{0n, Cut{3n}}, At{1n, Cut{4n}}], fresh(20n)))] ==
   [[Used{3n}, Used{4n}, Free{9n}], fresh(20n), fresh(20n)] : List<&2, List<&2, Block>>}

# The block between two kept ones is freed, and joins neither until they join.
law a_kept_block_is_no_free_neighbor:
  {[run(2n, [At{0n, Keep{}}, At{2n, Keep{}}, At{1n, Cut{1n}}, Release{0n}], [Used{3n}, Used{4n}, Used{5n}]),
    joined(2n, [Kept{3n}, Free{4n}, Kept{5n}])] == [[Kept{3n}, Free{4n}, Kept{5n}], [Free{16n}]] :
    List<&2, List<&2, Block>>}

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
