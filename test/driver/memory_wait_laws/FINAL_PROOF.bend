import Base
import ./LAWS.bend as W
import ./LARGEST.bend as R
import ./FINAL.bend as F

law a_wait_in_the_prefix_is_found:
  for +after: List<&2, Bool>
  {W.search(after, True{}) == True{} : Bool}

def a_wait_in_the_prefix_is_found(after):
  match after:
    case Nil{}: {==}
    case True{} <> _: {==}
    case False{} <> rest: a_wait_in_the_prefix_is_found(rest)

def W.a_final_offer_cannot_hide_a_wait(before, after):
  match before:
    case Nil{}: {==}
    case True{} <> _: a_wait_in_the_prefix_is_found(after)
    case False{} <> rest: W.a_final_offer_cannot_hide_a_wait(rest, after)

def conditions(+due: Bool, +quiet: Bool, +outstanding: Bool, bytes: Nat, +live: Bool) ->
    {F.decide(due, W.settle(quiet, W.EndOffered{}), outstanding, R.Holding{bytes, live}) ==
     Bool.and(due, Bool.and(quiet, Bool.and(Bool.not(outstanding), live))) : Bool}:
  match due quiet outstanding:
    case False{} _ _: {==}
    case True{} False{} _: {==}
    case True{} True{} True{}: {==}
    case True{} True{} False{}: {==}

def F.a_final_close_requires_and_uses_a_surviving_wait(before, after, queue, outstanding, bytes, live):
  %W.a_final_offer_cannot_hide_a_wait(before, after) : {
    F.finish(before, after, queue, outstanding, R.Holding{bytes, live}) ==
    Bool.and(_, Bool.and(W.only_dials(queue), Bool.and(Bool.not(outstanding), live))) : Bool}
  conditions(W.after_offer(before, after), W.only_dials(queue), outstanding, bytes, live)

def skip(+count: Nat, fallback: Bool) -> {W.search(F.clear(count), fallback) == fallback : Bool}:
  match count:
    case 0n: {==}
    case 1n+n: skip(n, fallback)

def empty(+before: Nat, +after: Nat) -> {W.after_offer(F.clear(before), False{} <> F.clear(after)) == False{} : Bool}:
  match after:
    case 0n: skip(before, False{})
    case 1n+n: empty(before, n)

def single(+due: Bool, +before: Nat, +after: Nat) ->
    {W.after_offer(F.clear(before), due <> F.clear(after)) == due : Bool}:
  match due:
    case True{}: {==}
    case False{}: empty(before, after)

def F.making_a_read_buffer_leaves_only_due_input_and_output(input, reads, writes, before, after, queue, winner):
  +due = W.either(W.out(input), W.out(writes))
  Equal.cong(Bool, Bool, x => F.decide(x, W.drain(W.EndOffered{}, False{}, queue), False{}, winner),
    W.after_offer(F.clear(before), due <> F.clear(after)), due, single(due, before, after))

def F.a_successful_last_read_without_due_output_spares_every_session(input, reads, writes, before, after, queue, winner, young):
  %Equal.sym(Bool, W.out(writes), False{}, young) : {
    F.finish(F.clear(before), _ <> F.clear(after), queue, False{}, winner) == False{} : Bool}
  %Equal.sym(Bool, W.after_offer(F.clear(before), False{} <> F.clear(after)), False{}, empty(before, after)) : {
    F.decide(_, W.drain(W.EndOffered{}, False{}, queue), False{}, winner) == False{} : Bool}
  {==}

def F.a_refused_last_read_still_reaches_a_live_winner(reads, writes, before, after, dials, bytes):
  match dials:
    case 0n: {==}
    case 1n+n: F.a_refused_last_read_still_reaches_a_live_winner(reads, writes, before, after, n, bytes)

def F.a_read_cannot_mask_an_expired_writer(input, reads, before, after, dials, bytes):
  match dials:
    case 0n: {==}
    case 1n+n: F.a_read_cannot_mask_an_expired_writer(input, reads, before, after, n, bytes)

def F.accepting_a_prefix_leaves_only_buffer_waits(input, reads, writes): {==}

def F.a_late_refusal_is_measured_next(cause):
  match cause:
    case W.Input{}: {==}
    case W.Reads{}: {==}
    case W.Writes{}: {==}

def F.a_session_counts_once_for_any_combination_of_waits(input, output, measured):
  match input output measured:
    case True{} True{} True{}: {==}
    case True{} True{} False{}: {==}
    case True{} False{} True{}: {==}
    case True{} False{} False{}: {==}
    case False{} True{} True{}: {==}
    case False{} True{} False{}: {==}
    case False{} False{} True{}: {==}
    case False{} False{} False{}: {==}

def F.retired_sessions_never_count(retry, measured): {==}

def F.a_completed_last_write_spares_the_session(mark, before, after, queue, winner):
  %Equal.sym(Bool, W.after_offer(F.clear(before), False{} <> F.clear(after)), False{}, empty(before, after)) : {
    F.decide(_, W.drain(W.EndOffered{}, False{}, queue), False{}, winner) == False{} : Bool}
  {==}

def F.a_successful_take_cannot_mask_an_expired_reader(mark, before, after, dials, bytes):
  match dials:
    case 0n: {==}
    case 1n+n: F.a_successful_take_cannot_mask_an_expired_reader(mark, before, after, n, bytes)

def no_room(+before: Nat, +after: Nat, +dials: Nat, +bytes: Nat) ->
    {F.RetryResult{F.retry(W.Waits{W.Through{}, W.Clear{}, W.Clear{}}, W.Refused{W.Input{}}, before, after,
       W.dials(dials), R.Holding{bytes, True{}})} == F.RetryResult{True{}} : F.Decision}:
  Equal.cong(Bool, F.Decision, x => F.RetryResult{x},
    F.retry(W.Waits{W.Through{}, W.Clear{}, W.Clear{}}, W.Refused{W.Input{}}, before, after, W.dials(dials), R.Holding{bytes, True{}}), True{},
    F.a_refused_last_read_still_reaches_a_live_winner(W.Clear{}, W.Clear{}, before, after, dials, bytes))

def F.a_crowded_reply_starts_or_keeps_the_same_input_wait(input, floor):
  match input:
    case W.Clear{}: {==}
    case W.Since{}: {==}
    case W.Through{}: {==}

def F.a_release_that_cannot_fit_keeps_waiting(input, floor):
  match input:
    case W.Clear{}: {==}
    case W.Since{}: {==}
    case W.Through{}: {==}

def F.queued_relief_precedes_the_last_read_and_the_close(ahead, rest, floor, fits, before, after, dials, bytes):
  match ahead:
    case 1n+n: F.queued_relief_precedes_the_last_read_and_the_close(n, rest, floor, fits, before, after, dials, bytes)
    case 0n:
      match floor fits:
        case True{} True{}:
          Equal.cong(Bool, F.Decision, x => F.RetryResult{x},
            F.retry(W.Waits{W.Through{}, W.Clear{}, W.Clear{}}, W.FrameRead{}, before, after, W.dials(dials), R.Holding{bytes, True{}}), False{},
            F.a_successful_last_read_without_due_output_spares_every_session(W.Through{}, W.Clear{}, W.Clear{},
              before, after, W.dials(dials), R.Holding{bytes, True{}}, {==}))
        case True{} False{}: no_room(before, after, dials, bytes)
        case False{} True{}: no_room(before, after, dials, bytes)
        case False{} False{}: no_room(before, after, dials, bytes)

def waiting(+retrying: F.Retry, bytes: Nat, +survivor: W.Wait) ->
    {F.retire(F.pending(retrying, True{}), bytes, survivor) == F.Remaining{0n, W.step(survivor, W.Restarted{})} : F.Remaining}:
  match retrying:
    case F.Retry{True{}, _}: {==}
    case F.Retry{False{}, True{}}: {==}
    case F.Retry{False{}, False{}}: {==}

def F.closing_a_waiter_uses_its_mark_from_before_the_reset(cause, retrying, bytes, survivor):
  match cause:
    case W.Input{}: waiting(retrying, bytes, survivor)
    case W.Reads{}: waiting(retrying, bytes, survivor)
    case W.Writes{}: waiting(retrying, bytes, survivor)

def F.closing_a_quiet_winner_preserves_the_request_and_later_wait(bytes, cause):
  match cause:
    case W.Input{}: {==}
    case W.Reads{}: {==}
    case W.Writes{}: {==}
