import Base

# The memory allocator's count of what is allocated, and its rule for refusing
# new work after an allocation was refused. Numbers here have no top.

# What each block costs is a table of one row for each length and one entry
# for each alignment, and zero past the end of either. A history has a finite
# number of blocks, so some table agrees with any cost rule on all of them,
# and a law for every table is a law for every rule that reads only a block's
# length and alignment.
#
# This ledger records successful changes. The admission model below
# covers a child that refuses to allocate or grow a block. Addresses and
# movement stay with Zig. A loan leaves the ledger like a free.
type Block is Data:
  Block{len: Nat, alignment: Nat}

def entry(row: List<&2, Nat>, alignment: Nat) -> Nat:
  match row alignment:
    case Nil{} _: 0n
    case bytes <> _ 0n: bytes
    case _ <> rest 1n+n: entry(rest, n)

def cost_at(table: List<&2, List<&2, Nat>>, len: Nat, alignment: Nat) -> Nat:
  match table len:
    case Nil{} _: 0n
    case row <> _ 0n: entry(row, alignment)
    case _ <> rest 1n+n: cost_at(rest, n, alignment)

def cost(table: List<&2, List<&2, Nat>>, block: Block) -> Nat:
  match block:
    case Block{len, alignment}: cost_at(table, len, alignment)

def costs(+table: List<&2, List<&2, Nat>>, live: List<&2, Block>) -> Nat:
  match live:
    case Nil{}: 0n
    case block <> rest: Nat.add(cost(table, block), costs(table, rest))

# One live block apart from the others.
type Pulled is Data:
  Absent{}
  Pulled{block: Block, rest: List<&2, Block>}

def past(first: Block, pulled: Pulled) -> Pulled:
  match pulled:
    case Absent{}: Absent{}
    case Pulled{block, rest}: Pulled{block, first <> rest}

def pull(live: List<&2, Block>, at: Nat) -> Pulled:
  match live at:
    case Nil{} _: Absent{}
    case block <> rest 0n: Pulled{block, rest}
    case block <> rest 1n+n: past(block, pull(rest, n))

# The count with the live blocks. A count asked to give back more than it has
# is broken from then on.
type Ledger is Data:
  Count{bytes: Nat, live: List<&2, Block>}
  Broken{}

def less(fits: Bool, part: Nat, bytes: Nat, live: List<&2, Block>) -> Ledger:
  match fits:
    case True{}: Count{Nat.sub(bytes, part), live}
    case False{}: Broken{}

def give_back(+part: Nat, +bytes: Nat, live: List<&2, Block>) -> Ledger:
  less(Nat.is_le(part, bytes), part, bytes, live)

# A resize gives back or takes the difference of the two costs.
def recharge(shrinks: Bool, +old: Nat, +new: Nat, +bytes: Nat, live: List<&2, Block>) -> Ledger:
  match shrinks:
    case True{}: give_back(Nat.sub(old, new), bytes, live)
    case False{}: Count{Nat.add(bytes, Nat.sub(new, old)), live}

type Change is Data:
  Allocate{len: Nat, alignment: Nat}
  Resize{at: Nat, len: Nat}
  Free{at: Nat}

def resize_pulled(+table: List<&2, List<&2, Nat>>, pulled: Pulled, +len: Nat, +bytes: Nat, live: List<&2, Block>)
  -> Ledger:
  match pulled:
    case Absent{}: Count{bytes, live}
    case Pulled{Block{+was, +alignment}, rest}:
      +old = cost(table, Block{was, alignment})
      +new = cost(table, Block{len, alignment})
      recharge(Nat.is_le(new, old), old, new, bytes, Block{len, alignment} <> rest)

def free_pulled(+table: List<&2, List<&2, Nat>>, pulled: Pulled, +bytes: Nat, live: List<&2, Block>) -> Ledger:
  match pulled:
    case Absent{}: Count{bytes, live}
    case Pulled{block, rest}: give_back(cost(table, block), bytes, rest)

def charge(+table: List<&2, List<&2, Nat>>, change: Change, ledger: Ledger) -> Ledger:
  match change ledger:
    case _ Broken{}: Broken{}
    case Allocate{+len, +alignment} Count{bytes, live}:
      Count{Nat.add(bytes, cost(table, Block{len, alignment})), Block{len, alignment} <> live}
    case Resize{at, len} Count{bytes, +live}: resize_pulled(table, pull(live, at), len, bytes, live)
    case Free{at} Count{bytes, +live}: free_pulled(table, pull(live, at), bytes, live)

def charge_all(+table: List<&2, List<&2, Nat>>, changes: List<&2, Change>, ledger: Ledger) -> Ledger:
  match changes:
    case Nil{}: ledger
    case change <> rest: charge_all(table, rest, charge(table, change, ledger))

# The live blocks alone, with no count.
def resized(pulled: Pulled, len: Nat, live: List<&2, Block>) -> List<&2, Block>:
  match pulled:
    case Absent{}: live
    case Pulled{Block{_, alignment}, rest}: Block{len, alignment} <> rest

def freed(pulled: Pulled, live: List<&2, Block>) -> List<&2, Block>:
  match pulled:
    case Absent{}: live
    case Pulled{_, rest}: rest

def change_live(change: Change, +live: List<&2, Block>) -> List<&2, Block>:
  match change:
    case Allocate{len, alignment}: Block{len, alignment} <> live
    case Resize{at, len}: resized(pull(live, at), len, live)
    case Free{at}: freed(pull(live, at), live)

def live_after(changes: List<&2, Change>, live: List<&2, Block>) -> List<&2, Block>:
  match changes:
    case Nil{}: live
    case change <> rest: live_after(rest, change_live(change, live))

# After every history the count is not broken and is the cost of the blocks
# that are live.
law the_count_is_what_the_live_blocks_cost:
  for +table: List<&2, List<&2, Nat>>
  for +changes: List<&2, Change>
  {charge_all(table, changes, Count{0n, Nil{}}) ==
    Count{costs(table, live_after(changes, Nil{})), live_after(changes, Nil{})} : Ledger}

law freeing_every_block_returns_the_count_to_zero:
  for +table: List<&2, List<&2, Nat>>
  for +changes: List<&2, Change>
  for none: {live_after(changes, Nil{}) == Nil{} : List<&2, Block>}
  {charge_all(table, changes, Count{0n, Nil{}}) == Count{0n, Nil{}} : Ledger}

law a_resize_of_equal_cost_leaves_the_count:
  for +table: List<&2, List<&2, Nat>>
  for +live: List<&2, Block>
  for +at: Nat
  for +was: Nat
  for +alignment: Nat
  for +rest: List<&2, Block>
  for +len: Nat
  for +bytes: Nat
  for there: {pull(live, at) == Pulled{Block{was, alignment}, rest} : Pulled}
  for equal: {cost(table, Block{len, alignment}) == cost(table, Block{was, alignment}) : Nat}
  {charge(table, Resize{at, len}, Count{bytes, live}) == Count{bytes, Block{len, alignment} <> rest} : Ledger}

# Lengths of 1 and 2 cost 4, and a length of 3 costs 9. A block grows with no
# change of cost, grows to a larger cost, and shrinks back beside another, and
# freeing both leaves zero.
law a_history_of_resizes_comes_back_to_zero:
  {[charge_all([[0n], [4n], [4n], [9n]], [Allocate{1n, 0n}, Resize{0n, 2n}], Count{0n, Nil{}}),
    charge_all([[0n], [4n], [4n], [9n]], [Allocate{1n, 0n}, Resize{0n, 2n}, Resize{0n, 3n}, Allocate{1n, 0n}],
      Count{0n, Nil{}}),
    charge_all([[0n], [4n], [4n], [9n]], [Allocate{1n, 0n}, Resize{0n, 2n}, Resize{0n, 3n}, Allocate{1n, 0n},
      Resize{1n, 1n}], Count{0n, Nil{}}),
    charge_all([[0n], [4n], [4n], [9n]], [Allocate{1n, 0n}, Resize{0n, 2n}, Resize{0n, 3n}, Allocate{1n, 0n},
      Resize{1n, 1n}, Free{1n}, Free{0n}], Count{0n, Nil{}})] ==
   [Count{4n, [Block{2n, 0n}]}, Count{13n, [Block{1n, 0n}, Block{3n, 0n}]},
    Count{8n, [Block{1n, 0n}, Block{1n, 0n}]}, Count{0n, Nil{}}] : List<&2, Ledger>}

# The allocator as its three marks, the count, what the pools in use hold
# above the count, the refused allocation nothing has made since, and whether
# the work running gives memory back. What is in use is the count and `above`,
# so it is never less than the count. The laws hold for marks in any order.
#
# Whether the heap has a place for an allocation, and how much its pools hold
# after a step, are given with the step. So the laws hold for every heap. A
# step that grows a block counts the bytes it adds and leaves a block of
# `whole` bytes, and it is the whole block a refusal waits for. A growth the
# count allows and the heap has no place for records nothing, because its
# owner then asks for the whole block.
type Memory is Data:
  Memory{soft: Nat, hard: Nat, limit: Nat, count: Nat, above: Nat, unmet: Nat, freeing: Bool}

type Step is Data:
  Alloc{bytes: Nat, place: Bool, above: Nat}
  Grow{adds: Nat, whole: Nat, place: Bool, above: Nat}
  Release{bytes: Nat, above: Nat}
  Freeing{on: Bool}
  Marks{soft: Nat, hard: Nat, limit: Nat}
  Forget{}

def mark(freeing: Bool, hard: Nat, limit: Nat) -> Nat:
  match freeing:
    case True{}: limit
    case False{}: hard

def counted(bytes: Nat, memory: Memory) -> Bool:
  match memory:
    case Memory{_, hard, limit, count, _, _, freeing}: Nat.is_le(Nat.add(count, bytes), mark(freeing, hard, limit))

# Whether an allocation is made: the count has room under the mark in force,
# and the heap has a place.
def made(bytes: Nat, place: Bool, memory: Memory) -> Bool:
  Bool.and(counted(bytes, memory), place)

def unmet(memory: Memory) -> Nat:
  match memory:
    case Memory{_, _, _, _, _, bytes, _}: bytes

def freeing(memory: Memory) -> Bool:
  match memory:
    case Memory{_, _, _, _, _, _, on}: on

# What stays unmet when an allocation is made: nothing when it is as large.
def after_made(enough: Bool, was: Nat) -> Nat:
  match enough:
    case True{}: 0n
    case False{}: was

# What stays unmet when an allocation is refused: the larger of the two, so a
# small refusal does not stand in for a large one. Work that frees leaves it.
def after_refused(freeing: Bool, +bytes: Nat, +was: Nat) -> Nat:
  match freeing:
    case True{}: was
    case False{}: Nat.max(bytes, was)

def allocate(is_made: Bool, +bytes: Nat, now: Nat, memory: Memory) -> Memory:
  match is_made memory:
    case True{} Memory{soft, hard, limit, count, _, +was, on}:
      Memory{soft, hard, limit, Nat.add(count, bytes), now, after_made(Nat.is_le(was, bytes), was), on}
    case False{} Memory{soft, hard, limit, count, above, was, +on}:
      Memory{soft, hard, limit, count, above, after_refused(on, bytes, was), on}

# A block grows by `adds` bytes to `whole`. The step is a growth the count
# sees: a block that changes length within what it already costs is no step.
# Made, it ends the wait of a
# refusal no larger than the whole block. Refused by the count, the bytes it
# adds are unmet.
def grow(is_made: Bool, counted: Bool, +adds: Nat, +whole: Nat, now: Nat, memory: Memory) -> Memory:
  match is_made memory:
    case True{} Memory{soft, hard, limit, count, _, +was, on}:
      Memory{soft, hard, limit, Nat.add(count, adds), now, after_made(Nat.is_le(was, whole), was), on}
    case False{} Memory{soft, hard, limit, count, above, was, +on}:
      Memory{soft, hard, limit, count, above, after_refused(Bool.or(on, counted), adds, was), on}

def step(change: Step, +memory: Memory) -> Memory:
  match change memory:
    case Alloc{+bytes, place, now} _: allocate(made(bytes, place, memory), bytes, now, memory)
    case Grow{+adds, +whole, place, now} _: grow(made(adds, place, memory), counted(adds, memory), adds, whole, now, memory)
    case Release{bytes, now} Memory{soft, hard, limit, count, _, was, on}:
      Memory{soft, hard, limit, Nat.sub(count, bytes), now, was, on}
    case Freeing{now} Memory{soft, hard, limit, count, above, was, _}:
      Memory{soft, hard, limit, count, above, was, now}
    case Marks{soft, hard, limit} Memory{_, _, _, count, above, _, on}:
      Memory{soft, hard, limit, count, above, 0n, on}
    case Forget{} Memory{soft, hard, limit, count, above, _, on}: Memory{soft, hard, limit, count, above, 0n, on}

def run(steps: List<&2, Step>, memory: Memory) -> Memory:
  match steps:
    case Nil{}: memory
    case change <> rest: run(rest, step(change, memory))

def some(bytes: Nat) -> Bool:
  match bytes:
    case 0n: False{}
    case 1n+_: True{}

def refuses_new(memory: Memory) -> Bool:
  match memory:
    case Memory{soft, _, _, count, above, was, _}: Bool.or(Nat.is_le(soft, Nat.add(count, above)), some(was))

# Whether a step ends the wait of a refused allocation of these bytes: one at
# least as large is made, a block grows to be as large, the limits change, or
# the owner forgets it.
def ends_wait(change: Step, bytes: Nat, memory: Memory) -> Bool:
  match change:
    case Alloc{+asked, place, _}: Bool.and(made(asked, place, memory), Nat.is_le(bytes, asked))
    case Grow{adds, whole, place, _}: Bool.and(made(adds, place, memory), Nat.is_le(bytes, whole))
    case Release{_, _}: False{}
    case Freeing{_}: False{}
    case Marks{_, _, _}: True{}
    case Forget{}: True{}

def still_waits(steps: List<&2, Step>, +bytes: Nat, +memory: Memory) -> Bool:
  match steps:
    case Nil{}: True{}
    case +change <> rest:
      Bool.and(Bool.not(ends_wait(change, bytes, memory)), still_waits(rest, bytes, step(change, memory)))

# The refused allocation may be any of those a history refuses. Later ones,
# smaller or larger, do not end its wait.
law a_refused_allocation_waits_through_later_ones:
  for +bytes: Nat
  for +place: Bool
  for +now: Nat
  for +memory: Memory
  for +steps: List<&2, Step>
  for refused: {made(1n+bytes, place, memory) == False{} : Bool}
  for started: {freeing(memory) == False{} : Bool}
  for waits: {still_waits(steps, 1n+bytes, step(Alloc{1n+bytes, place, now}, memory)) == True{} : Bool}
  {refuses_new(run(steps, step(Alloc{1n+bytes, place, now}, memory))) == True{} : Bool}

law a_smaller_allocation_does_not_end_the_wait:
  for +bytes: Nat
  for +gap: Nat
  for +place: Bool
  for +now: Nat
  for +memory: Memory
  for waiting: {unmet(memory) == 1n+Nat.add(bytes, gap) : Nat}
  for is_made: {made(bytes, place, memory) == True{} : Bool}
  {unmet(step(Alloc{bytes, place, now}, memory)) == 1n+Nat.add(bytes, gap) : Nat}

# New work that waited forever would satisfy the two laws above.
law an_allocation_as_large_ends_the_wait:
  for +was: Nat
  for +extra: Nat
  for +place: Bool
  for +now: Nat
  for +memory: Memory
  for waiting: {unmet(memory) == was : Nat}
  for is_made: {made(Nat.add(was, extra), place, memory) == True{} : Bool}
  {unmet(step(Alloc{Nat.add(was, extra), place, now}, memory)) == 0n : Nat}

# A block that grows to the size refused ends the wait, though it takes fewer
# bytes than the allocation that was refused in its place.
law a_block_grown_as_large_ends_the_wait:
  for +was: Nat
  for +extra: Nat
  for +adds: Nat
  for +place: Bool
  for +now: Nat
  for +memory: Memory
  for waiting: {unmet(memory) == was : Nat}
  for is_made: {made(adds, place, memory) == True{} : Bool}
  {unmet(step(Grow{adds, Nat.add(was, extra), place, now}, memory)) == 0n : Nat}

law forgetting_ends_the_wait:
  for +memory: Memory
  {unmet(step(Forget{}, memory)) == 0n : Nat}

# A step of work that frees leaves nothing more unmet than there was.
law work_that_frees_never_starts_a_wait:
  for +change: Step
  for +memory: Memory
  for frees: {freeing(memory) == True{} : Bool}
  {Nat.is_le(unmet(step(change, memory)), unmet(memory)) == True{} : Bool}

# New work is refused in exactly two cases, and in no other.
law new_work_starts_below_the_soft_limit_when_nothing_waits:
  for +hard: Nat
  for +limit: Nat
  for +count: Nat
  for +above: Nat
  for +gap: Nat
  for +on: Bool
  {refuses_new(Memory{1n+Nat.add(Nat.add(count, above), gap), hard, limit, count, above, 0n, on}) == False{} : Bool}

law new_work_is_refused_when_the_soft_limit_is_in_use:
  for +soft: Nat
  for +hard: Nat
  for +limit: Nat
  for +count: Nat
  for +above: Nat
  for +was: Nat
  for +on: Bool
  for reached: {Nat.is_le(soft, Nat.add(count, above)) == True{} : Bool}
  {refuses_new(Memory{soft, hard, limit, count, above, was, on}) == True{} : Bool}

law new_work_is_refused_while_an_allocation_waits:
  for +soft: Nat
  for +hard: Nat
  for +limit: Nat
  for +count: Nat
  for +above: Nat
  for +was: Nat
  for +on: Bool
  {refuses_new(Memory{soft, hard, limit, count, above, 1n+was, on}) == True{} : Bool}

# A count at the soft limit is enough to refuse new work, whatever the pools
# hold.
law new_work_is_refused_when_the_count_reaches_the_soft_limit:
  for +soft: Nat
  for +hard: Nat
  for +limit: Nat
  for +count: Nat
  for +above: Nat
  for +was: Nat
  for +on: Bool
  for reached: {Nat.is_le(soft, count) == True{} : Bool}
  {refuses_new(Memory{soft, hard, limit, count, above, was, on}) == True{} : Bool}

def makes_all(steps: List<&2, Step>, +memory: Memory) -> Bool:
  match steps:
    case Nil{}: True{}
    case Alloc{+bytes, +place, now} <> rest:
      Bool.and(made(bytes, place, memory), makes_all(rest, step(Alloc{bytes, place, now}, memory)))
    case Grow{+adds, +whole, +place, now} <> rest:
      Bool.and(made(adds, place, memory), makes_all(rest, step(Grow{adds, whole, place, now}, memory)))
    case Release{bytes, now} <> rest: makes_all(rest, step(Release{bytes, now}, memory))
    case Freeing{on} <> rest: makes_all(rest, step(Freeing{on}, memory))
    case Marks{soft, hard, limit} <> rest: makes_all(rest, step(Marks{soft, hard, limit}, memory))
    case Forget{} <> rest: makes_all(rest, step(Forget{}, memory))

law a_history_with_no_refusal_leaves_nothing_waiting:
  for +steps: List<&2, Step>
  for +memory: Memory
  for +none: {unmet(memory) == 0n : Nat}
  for +all: {makes_all(steps, memory) == True{} : Bool}
  {unmet(run(steps, memory)) == 0n : Nat}

# The marks are 10, 20, and 30. An allocation of 8 is refused at a count of
# 15. One of 2 is refused for want of a place and then made, and the 8 still
# waits with little in use. Making the 8 ends it.
law a_large_refusal_outlasts_a_small_one:
  {[refuses_new(run([Alloc{8n, True{}, 0n}], Memory{10n, 20n, 30n, 15n, 0n, 0n, False{}})),
    refuses_new(run([Alloc{8n, True{}, 0n}, Release{15n, 0n}, Alloc{2n, False{}, 0n}, Alloc{2n, True{}, 0n}],
      Memory{10n, 20n, 30n, 15n, 0n, 0n, False{}})),
    refuses_new(run([Alloc{8n, True{}, 0n}, Release{15n, 0n}, Alloc{2n, False{}, 0n}, Alloc{2n, True{}, 0n},
      Release{2n, 0n}, Alloc{8n, True{}, 0n}], Memory{10n, 20n, 30n, 15n, 0n, 0n, False{}})),
    still_waits([Release{15n, 0n}, Alloc{2n, False{}, 0n}, Alloc{2n, True{}, 0n}], 8n,
      run([Alloc{8n, True{}, 0n}], Memory{10n, 20n, 30n, 15n, 0n, 0n, False{}}))] ==
   [True{}, True{}, False{}, True{}] : List<&2, Bool>}

# A failed child operation cannot change the charge, even if a hard
# limit would have allowed every byte it asked for.
def charged(memory: Memory) -> Nat:
  match memory:
    case Memory{_, _, _, count, _, _, _}: count

law an_allocation_without_a_place_charges_nothing:
  for +memory: Memory
  for +bytes: Nat
  for +now: Nat
  {charged(step(Alloc{bytes, False{}, now}, memory)) == charged(memory) : Nat}

law a_growth_without_a_place_keeps_the_old_charge:
  for +memory: Memory
  for +adds: Nat
  for +whole: Nat
  for +now: Nat
  {charged(step(Grow{adds, whole, False{}, now}, memory)) == charged(memory) : Nat}

# At the last clock reading no owner remains to repeat an allocation.
# A held retry is still an owner even without a measured wait.
def retire(+waiting: Bool, +held: Bool, memory: Memory) -> Memory:
  match waiting held:
    case False{} False{}: step(Forget{}, memory)
    case _ _: memory

law a_held_retry_keeps_its_request:
  for +waiting: Bool
  for +memory: Memory
  {retire(waiting, True{}, memory) == memory : Memory}

law a_measured_wait_keeps_its_request:
  for +held: Bool
  for +memory: Memory
  {retire(True{}, held, memory) == memory : Memory}

law the_last_idle_tick_reopens_admission_only_below_soft:
  for +soft: Nat
  for +hard: Nat
  for +limit: Nat
  for +count: Nat
  for +above: Nat
  for +was: Nat
  for +on: Bool
  {refuses_new(retire(False{}, False{}, Memory{soft, hard, limit, count, above, was, on})) ==
   Nat.is_le(soft, Nat.add(count, above)) : Bool}
