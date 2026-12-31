import Base
import ./LAWS.bend as W
import ./LARGEST.bend as R
import ./INPUT.bend as I

# At the last drain the cursor may have moved, the offered session
# may have gone, and another effect may have been queued. Slots say
# whether a live session still has a measured wait, after the offer.
# The selected holding need not belong to a waiting session.
def decide(+due: Bool, +drained: W.Drained, outstanding: Bool, winner: R.Candidate) -> Bool:
  match due drained:
    case True{} W.EndedOne{}: R.end(outstanding, winner)
    case _ _: False{}

def finish(before: List<&2, Bool>, after: List<&2, Bool>, queue: List<&2, W.Queued>, outstanding: Bool, winner: R.Candidate) -> Bool:
  decide(W.after_offer(before, after), W.drain(W.EndOffered{}, False{}, queue), outstanding, winner)

# Compare the rotating search and the drain with a straight walk and
# the four conditions for closing. Includes an empty table and stale turns.
law a_final_close_requires_and_uses_a_surviving_wait:
  for +before: List<&2, Bool>
  for +after: List<&2, Bool>
  for +queue: List<&2, W.Queued>
  for +outstanding: Bool
  for +bytes: Nat
  for +live: Bool
  {finish(before, after, queue, outstanding, R.Holding{bytes, live}) ==
   Bool.and(W.search(before, W.search(after, False{})),
     Bool.and(W.only_dials(queue), Bool.and(Bool.not(outstanding), live))) : Bool}

# All other slots cleared, at any position on either side of the turn.
def clear(count: Nat) -> List<&2, Bool>:
  match count:
    case 0n: Nil{}
    case 1n+n: False{} <> clear(n)

def retry(wait: W.Wait, event: W.Happening, before: Nat, after: Nat, queue: List<&2, W.Queued>, winner: R.Candidate) -> Bool:
  finish(clear(before), W.due(W.step(wait, event)) <> clear(after), queue, False{}, winner)

# A transport can get its read buffer between the patience clock and
# the action drain. No frame has been read yet. Both other causes count.
law making_a_read_buffer_leaves_only_due_input_and_output:
  for +input: W.Mark
  for +reads: W.Mark
  for +writes: W.Mark
  for +before: Nat
  for +after: Nat
  for +queue: List<&2, W.Queued>
  for +winner: R.Candidate
  {retry(W.Waits{input, reads, writes}, W.Ended{W.Reads{}}, before, after, queue, winner) ==
   decide(W.either(W.out(input), W.out(writes)), W.drain(W.EndOffered{}, False{}, queue), False{}, winner) : Bool}

law a_successful_last_read_without_due_output_spares_every_session:
  for +input: W.Mark
  for +reads: W.Mark
  for +writes: W.Mark
  for +before: Nat
  for +after: Nat
  for +queue: List<&2, W.Queued>
  for +winner: R.Candidate
  for young: {W.out(writes) == False{} : Bool}
  {retry(W.Waits{input, reads, writes}, W.FrameRead{}, before, after, queue, winner) == False{} : Bool}

law a_refused_last_read_still_reaches_a_live_winner:
  for +reads: W.Mark
  for +writes: W.Mark
  for +before: Nat
  for +after: Nat
  for +dials: Nat
  for +bytes: Nat
  {retry(W.Waits{W.Through{}, reads, writes}, W.Refused{W.Input{}}, before, after, W.dials(dials), R.Holding{bytes, True{}}) == True{} : Bool}

law a_read_cannot_mask_an_expired_writer:
  for +input: W.Mark
  for +reads: W.Mark
  for +before: Nat
  for +after: Nat
  for +dials: Nat
  for +bytes: Nat
  {retry(W.Waits{input, reads, W.Through{}}, W.FrameRead{}, before, after, W.dials(dials), R.Holding{bytes, True{}}) == True{} : Bool}

# Keeping a partial packet ends only the wait for its input. No frame
# has been dispatched. A stopped wire has no remaining causes at all.
law accepting_a_prefix_leaves_only_buffer_waits:
  for +input: W.Mark
  for +reads: W.Mark
  for +writes: W.Mark
  {W.step(W.Waits{input, reads, writes}, W.Ended{W.Input{}}) == W.Waits{W.Clear{}, reads, writes} : W.Wait}

law a_late_refusal_is_measured_next:
  for +cause: W.Cause
  {W.follow_all([W.Restarted{}, W.Measured{}], W.follow(W.Clear{}, cause, W.Refused{cause}), cause) == W.Through{} : W.Mark}

# An offer requests a retry in both directions. A read or take ends
# only its own retry. A session can still be measured with no retry
# queued, or have bytes to retry after relief cleared the marks.
type Retry is Data:
  Retry{input: Bool, output: Bool}

def pending(+retry: Retry, measured: Bool) -> Bool:
  match retry:
    case Retry{input, output}: W.either(W.either(input, output), measured)

def unit(+waiting: Bool) -> Nat:
  match waiting:
    case True{}: 1n
    case False{}: 0n

def held(+live: Bool, retry: Retry, measured: Bool) -> Nat:
  match live:
    case False{}: 0n
    case True{}: unit(pending(retry, measured))

# Only an entirely idle session is absent from the live count.
def expected(+measured: Bool, +input: Bool, +output: Bool) -> Nat:
  match measured input output:
    case False{} False{} False{}: 0n
    case _ _ _: 1n

law a_session_counts_once_for_any_combination_of_waits:
  for +input: Bool
  for +output: Bool
  for +measured: Bool
  {held(True{}, Retry{input, output}, measured) == expected(measured, input, output) : Nat}

law retired_sessions_never_count:
  for +retry: Retry
  for +measured: Bool
  {held(False{}, retry, measured) == 0n : Nat}

# The wait, rather than the retry slot, decides whether a final writer
# still needs memory after its turn.
law a_completed_last_write_spares_the_session:
  for +mark: W.Mark
  for +before: Nat
  for +after: Nat
  for +queue: List<&2, W.Queued>
  for +winner: R.Candidate
  {retry(W.Waits{W.Clear{}, W.Clear{}, mark}, W.taken(W.BufferMade{}), before, after, queue, winner) == False{} : Bool}

law a_successful_take_cannot_mask_an_expired_reader:
  for +mark: W.Mark
  for +before: Nat
  for +after: Nat
  for +dials: Nat
  for +bytes: Nat
  {retry(W.Waits{W.Through{}, W.Clear{}, mark}, W.taken(W.BufferMade{}), before, after, W.dials(dials), R.Holding{bytes, True{}}) == True{} : Bool}

# A release can use the removal band and still fail to allocate.
# Only a frame the Host actually read ends an input wait.
def outcome(+action: I.Action, +allocated: Bool) -> W.Happening:
  match action allocated:
    case I.Hold{} _: W.Refused{W.Input{}}
    case I.Retry{} _: W.Refused{W.Input{}}
    case _ False{}: W.Refused{W.Input{}}
    case _ True{}: W.FrameRead{}

def on_retry(+input: W.Mark) -> W.Mark:
  match input:
    case W.Clear{}: W.Since{}
    case _: input

law a_crowded_reply_starts_or_keeps_the_same_input_wait:
  for +input: W.Mark
  for +floor: Bool
  {W.follow(input, W.Input{}, outcome(I.sort(True{}, I.NewCall{}, floor, False{}), True{})) == on_retry(input) : W.Mark}

law a_release_that_cannot_fit_keeps_waiting:
  for +input: W.Mark
  for +floor: Bool
  {W.follow(input, W.Input{}, outcome(I.sort(True{}, I.Release{}, floor, False{}), False{})) == on_retry(input) : W.Mark}

# A queued effect can change whether the retained call fits, without
# taking the Host below soft. One live input has run out of patience.
# The first drain still has the effect. The second sees the resulting
# floor and placement, with only dials left in the queue.
type Decision is Data:
  Premature{}
  RetryResult{closed: Bool}

def resume(+first: W.Drained, floor: Bool, fits: Bool, before: Nat, after: Nat, dials: Nat, bytes: Nat) -> Decision:
  match first:
    case W.EndedOne{}: Premature{}
    case W.Kept{_}:
      +wait = W.step(W.Waits{W.Since{}, W.Clear{}, W.Clear{}}, W.Measured{})
      +event = outcome(I.sort(False{}, I.NewCall{}, floor, fits), True{})
      RetryResult{retry(wait, event, before, after, W.dials(dials), R.Holding{bytes, True{}})}

law queued_relief_precedes_the_last_read_and_the_close:
  for +ahead: Nat
  for +rest: List<&2, W.Queued>
  for +floor: Bool
  for +fits: Bool
  for +before: Nat
  for +after: Nat
  for +dials: Nat
  for +bytes: Nat
  {resume(W.drain(W.EndOwed{}, False{}, W.then_queued(W.dials(ahead), W.EffectQueued{} <> rest)),
          floor, fits, before, after, dials, bytes) ==
   RetryResult{Bool.not(Bool.and(fits, floor))} : Decision}

# Selection snapshots the winner before retiring measured causes.
# The Host cannot attribute a refused allocation more precisely than
# whether this session was waiting. Another session can wait as well.
def marked(+mark: W.Mark) -> Bool:
  match mark:
    case W.Clear{}: False{}
    case _: True{}

def any_mark(+wait: W.Wait) -> Bool:
  match wait:
    case W.Waits{a, b, c}: W.either(marked(a), W.either(marked(b), marked(c)))

type Remaining is Data:
  Remaining{unmet: Nat, survivor: W.Wait}

def retire(+waited: Bool, bytes: Nat, survivor: W.Wait) -> Remaining:
  match waited:
    case True{}: Remaining{0n, W.step(survivor, W.Restarted{})}
    case False{}: Remaining{bytes, W.step(survivor, W.Restarted{})}

def close(winner: W.Wait, retrying: Retry, bytes: Nat, survivor: W.Wait) -> Remaining:
  retire(pending(retrying, any_mark(winner)), bytes, survivor)

law closing_a_waiter_uses_its_mark_from_before_the_reset:
  for +cause: W.Cause
  for +retrying: Retry
  for +bytes: Nat
  for +survivor: W.Wait
  {close(W.step(W.step(W.Waits{W.Clear{}, W.Clear{}, W.Clear{}}, W.Refused{cause}), W.Measured{}),
         retrying, bytes, survivor) == Remaining{0n, W.step(survivor, W.Restarted{})} : Remaining}

law closing_a_quiet_winner_preserves_the_request_and_later_wait:
  for +bytes: Nat
  for +cause: W.Cause
  {close(W.Waits{W.Clear{}, W.Clear{}, W.Clear{}}, Retry{False{}, False{}}, bytes,
         W.step(W.Waits{W.Clear{}, W.Clear{}, W.Clear{}}, W.Refused{cause})) ==
   Remaining{bytes, W.step(W.Waits{W.Clear{}, W.Clear{}, W.Clear{}}, W.Refused{cause})} : Remaining}
