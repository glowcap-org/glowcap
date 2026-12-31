import Base

# A store held to its disk can be full: every page its engine may use holds
# something, but the pages the engine holds back. An engine that copies each
# page a batch changes writes a delete into free pages, and gives the pages
# the delete freed to the batch after the next. So a batch that wrote every
# free page would leave the next delete none, and no later commit to free
# any. These laws are the rule that prevents it: one batch writes no more
# than a share of the pages held back.
#
# The laws are for batches that free at least the pages they write, as a
# delete or a rewrite no larger does. They say nothing of a disk that shrinks
# under a store until fewer than two shares are free, and nothing of how many
# pages one delete writes. The engine's own tests hold that under a share.
# The numbers have no top.

# Whether `level` has come up to `mark`.
def reaches(+mark: Nat, +level: Nat) -> Bool:
  match mark level:
    case 0n _: True{}
    case 1n+_ 0n: False{}
    case 1n+m 1n+l: reaches(m, l)

# The free pages the largest batch leaves. It writes a share, or every free
# page where fewer than a share are free.
def left(+share: Nat, +free: Nat) -> Nat:
  match share free:
    case 0n f: f
    case 1n+_ 0n: 0n
    case 1n+s 1n+f: left(s, f)

# The free pages the batch after the largest one finds: what that batch left
# and the pages the batch before it freed.
def found(+share: Nat, +free: Nat, +freed_before: Nat) -> Nat:
  Nat.add(left(share, free), freed_before)

# While two shares are free or about to be, the next batch finds a share
# free, whatever the batch before it wrote. Here a share and `more` are free,
# and `given` says that with the pages about to be free they are two shares
# and `slack`.
law the_next_batch_finds_a_share_after_a_batch_that_wrote_one:
  for +share: Nat
  for +more: Nat
  for +freed_before: Nat
  for +slack: Nat
  for +given: {Nat.add(share, slack) == Nat.add(more, freed_before) : Nat}
  {reaches(share, found(share, Nat.add(share, more), freed_before)) == True{} : Bool}

# The same where fewer than a share were free and the batch wrote them all.
# A share is `free` and `short` and one more, so the pages about to be free
# are a share, the pages short of one, and `slack`.
law the_next_batch_finds_a_share_after_a_batch_that_wrote_every_free_page:
  for +free: Nat
  for +short: Nat
  for +slack: Nat
  {reaches(Nat.add(free, 1n+short), found(Nat.add(free, 1n+short), free, Nat.add(Nat.add(free, 1n+short), 1n+Nat.add(short, slack)))) == True{} : Bool}

# The laws above need two shares free or about to be before every batch. A
# batch that frees what it writes and `extra` leaves no fewer: the pages it
# left, the pages freed before it, and its own are the count before it and
# `extra`.
law the_pages_free_or_about_to_be_never_fall:
  for +share: Nat
  for +more: Nat
  for +freed_before: Nat
  for +extra: Nat
  {reaches(Nat.add(Nat.add(more, freed_before), share), Nat.add(Nat.add(found(share, Nat.add(share, more), freed_before), share), extra)) == True{} : Bool}

# A store comes to the pages held back with all of them free. Any split of
# them into two shares or more starts it with two shares.
law the_pages_held_back_start_as_two_shares:
  for +share: Nat
  for +rest: Nat
  {reaches(Nat.add(share, share), Nat.add(Nat.add(share, share), rest)) == True{} : Bool}

# After a disk shrinks, a collection can still own pages from before
# the change. The share sets a proposed ceiling for the other pages.
def available(+wall: Nat, +borrowed: Nat, proposed: Nat) -> Nat:
  Nat.min(left(borrowed, wall), proposed)

law a_delete_never_spends_pages_the_collector_still_holds:
  for +borrowed: Nat
  for +room: Nat
  for +proposed: Nat
  {reaches(available(Nat.add(borrowed, room), borrowed, proposed), room) == True{} : Bool}

law a_delete_can_use_its_whole_share_when_it_fits:
  for +borrowed: Nat
  for +proposed: Nat
  for +extra: Nat
  {available(Nat.add(borrowed, Nat.add(proposed, extra)), borrowed, proposed) == proposed : Nat}

# The engine tests kept bytes. Callers compare total bytes against the
# reported threshold, including the collector's loan on both sides.
law reported_refusal_agrees_with_admission_during_collection:
  for +borrowed: Nat
  for +soft: Nat
  for +kept: Nat
  {Nat.is_le(Nat.add(borrowed, soft), Nat.add(borrowed, kept)) == Nat.is_le(soft, kept) : Bool}
