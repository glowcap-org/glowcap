import Base

# One session's wait for the Host's memory. A session can wait for three
# things at once: its input, the buffer its transport reads into, and the
# buffer for the wire form of its next sealed frame. Each is marked by
# itself. The Host measures waits in whole patiences: a cause refused before
# one boundary and still refused at the next has outlasted a patience, and
# only then may the Host end a session for it.
type Cause is Data:
  Input{}
  Reads{}
  Writes{}

type Mark is Data:
  Clear{}
  Since{}
  Through{}

type Happening is Data:
  Refused{cause: Cause}
  Ended{cause: Cause}
  FrameRead{}
  Measured{}
  Restarted{}
  Stopped{}

def same(a: Cause, b: Cause) -> Bool:
  match a b:
    case Input{} Input{}: True{}
    case Input{} Reads{}: False{}
    case Input{} Writes{}: False{}
    case Reads{} Input{}: False{}
    case Reads{} Reads{}: True{}
    case Reads{} Writes{}: False{}
    case Writes{} Input{}: False{}
    case Writes{} Reads{}: False{}
    case Writes{} Writes{}: True{}

# A refusal begins a wait and never starts one over.
def refused(own: Bool, mark: Mark) -> Mark:
  match own mark:
    case True{} Clear{}: Since{}
    case True{} Since{}: Since{}
    case True{} Through{}: Through{}
    case False{} _: mark

def ended(own: Bool, mark: Mark) -> Mark:
  match own:
    case True{}: Clear{}
    case False{}: mark

# A frame read took the session's input and the buffer it was read into.
# Output still waits for its own buffer.
def read(cause: Cause, mark: Mark) -> Mark:
  match cause:
    case Input{}: Clear{}
    case Reads{}: Clear{}
    case Writes{}: mark

def measured(mark: Mark) -> Mark:
  match mark:
    case Clear{}: Clear{}
    case Since{}: Through{}
    case Through{}: Through{}

# The Host ended a session for the waits a boundary had measured, so those
# start over. A wait that began since keeps its place.
def restarted(mark: Mark) -> Mark:
  match mark:
    case Clear{}: Clear{}
    case Since{}: Since{}
    case Through{}: Clear{}

# The mark of `cause` once `event` has happened.
def follow(mark: Mark, cause: Cause, event: Happening) -> Mark:
  match event:
    case Refused{of}: refused(same(of, cause), mark)
    case Ended{of}: ended(same(of, cause), mark)
    case FrameRead{}: read(cause, mark)
    case Measured{}: measured(mark)
    case Restarted{}: restarted(mark)
    case Stopped{}: Clear{}

def follow_all(events: List<&2, Happening>, mark: Mark, +cause: Cause) -> Mark:
  match events:
    case Nil{}: mark
    case event <> rest: follow_all(rest, follow(mark, cause, event), cause)

type Wait is Data:
  Waits{input: Mark, reads: Mark, writes: Mark}

def step(wait: Wait, +event: Happening) -> Wait:
  match wait:
    case Waits{input, reads, writes}: Waits{follow(input, Input{}, event), follow(reads, Reads{}, event), follow(writes, Writes{}, event)}

def mark_of(wait: Wait, cause: Cause) -> Mark:
  match wait cause:
    case Waits{input, _, _} Input{}: input
    case Waits{_, reads, _} Reads{}: reads
    case Waits{_, _, writes} Writes{}: writes

def out(mark: Mark) -> Bool:
  match mark:
    case Clear{}: False{}
    case Since{}: False{}
    case Through{}: True{}

def either(a: Bool, b: Bool) -> Bool:
  match a:
    case True{}: True{}
    case False{}: b

# Whether a cause has outlasted a patience, so the Host may end a session.
def due(wait: Wait) -> Bool:
  match wait:
    case Waits{input, reads, writes}: either(out(input), either(out(reads), out(writes)))

# One of the two causes that are not `cause`.
type Turn is Data:
  Next{}
  Last{}

def other(cause: Cause, turn: Turn) -> Cause:
  match cause turn:
    case Input{} Next{}: Reads{}
    case Input{} Last{}: Writes{}
    case Reads{} Next{}: Writes{}
    case Reads{} Last{}: Input{}
    case Writes{} Next{}: Input{}
    case Writes{} Last{}: Reads{}

# What can happen to a session while one of its causes stays refused: any
# refusal again, the end of another cause, and patience boundaries.
type Standing is Data:
  Again{of: Cause}
  OtherEnded{turn: Turn}
  Boundary{}

def standing(events: List<&2, Standing>, +cause: Cause, rest: List<&2, Happening>) -> List<&2, Happening>:
  match events:
    case Nil{}: rest
    case Again{of} <> more: Refused{of} <> standing(more, cause, rest)
    case OtherEnded{turn} <> more: Ended{other(cause, turn)} <> standing(more, cause, rest)
    case Boundary{} <> more: Measured{} <> standing(more, cause, rest)

# Everything that can happen to a session between two patience boundaries.
type Within is Data:
  Refuse{of: Cause}
  End{of: Cause}
  Read{}
  Restart{}
  Stop{}

def within(events: List<&2, Within>) -> List<&2, Happening>:
  match events:
    case Nil{}: Nil{}
    case Refuse{of} <> more: Refused{of} <> within(more)
    case End{of} <> more: Ended{of} <> within(more)
    case Read{} <> more: FrameRead{} <> within(more)
    case Restart{} <> more: Restarted{} <> within(more)
    case Stop{} <> more: Stopped{} <> within(more)

# A session's wait is its three causes, and each is stepped by itself.
law each_cause_is_stepped_by_itself:
  for +wait: Wait
  for +cause: Cause
  for +event: Happening
  {mark_of(step(wait, event), cause) == follow(mark_of(wait, cause), cause, event) : Mark}

def evolve(events: List<&2, Happening>, wait: Wait) -> Wait:
  match events:
    case Nil{}: wait
    case event <> rest: evolve(rest, step(wait, event))

law every_cause_tracks_its_own_history:
  for +events: List<&2, Happening>
  for +wait: Wait
  for +cause: Cause
  {mark_of(evolve(events, wait), cause) == follow_all(events, mark_of(wait, cause), cause) : Mark}

# A buffer that is made ends the wait for it, however many times it was
# refused first and however long that took.
law an_end_is_the_end_of_its_own_cause:
  for +mark: Mark
  for +cause: Cause
  {follow(mark, cause, Ended{cause}) == Clear{} : Mark}

# One buffer made does not stand in for another, or for the session's input.
law an_end_leaves_every_other_cause:
  for +mark: Mark
  for +cause: Cause
  for +turn: Turn
  {follow(mark, cause, Ended{other(cause, turn)}) == mark : Mark}

law a_frame_read_ends_the_wait_for_input:
  for +mark: Mark
  {follow(mark, Input{}, FrameRead{}) == Clear{} : Mark}

law a_frame_read_ends_the_wait_for_its_buffer:
  for +mark: Mark
  {follow(mark, Reads{}, FrameRead{}) == Clear{} : Mark}

law a_frame_read_leaves_output_waiting:
  for +mark: Mark
  {follow(mark, Writes{}, FrameRead{}) == mark : Mark}

# Ending no one would satisfy the laws above. A cause that stays refused is
# not started over by anything that happens to the session meanwhile, so it
# has run out at the first boundary after its refusal.
law a_cause_that_stays_refused_runs_out:
  for +mark: Mark
  for +cause: Cause
  for +before: List<&2, Standing>
  for +after: List<&2, Standing>
  {follow_all(standing(before, cause, Measured{} <> standing(after, cause, Nil{})), follow(mark, cause, Refused{cause}), cause) == Through{} : Mark}

# A clock reading can find room while the deadline is still ahead,
# or after it has already asked the drain for a decision.
def observed(+refusing: Bool, +expired: Bool, mark: Mark) -> Mark:
  match refusing expired:
    case False{} _: Clear{}
    case True{} _: mark

law continuous_refusal_keeps_the_mark_until_the_decision:
  for +mark: Mark
  for +expired: Bool
  {observed(True{}, expired, mark) == mark : Mark}

law relief_breaks_the_wait_at_any_clock_reading:
  for +mark: Mark
  for +expired: Bool
  for +events: List<&2, Within>
  for +cause: Cause
  {out(follow_all(within(events), observed(False{}, expired, mark), cause)) == False{} : Bool}

# No session is ended for a wait younger than a patience.
law no_wait_runs_out_within_a_patience:
  for +events: List<&2, Within>
  for +cause: Cause
  {out(follow_all(within(events), Clear{}, cause)) == False{} : Bool}

# When the Host ends a session for the waits a boundary measured, no wait is
# due any longer, so one end is not followed by another for the same wait.
law an_end_leaves_no_wait_due:
  for +wait: Wait
  {due(step(wait, Restarted{})) == False{} : Bool}

# A limit that stops refusing, and a session that ends, leave no wait.
law a_stop_leaves_no_wait:
  for +wait: Wait
  {step(wait, Stopped{}) == Waits{Clear{}, Clear{}, Clear{}} : Wait}

# A take of a sealed session's output asks for one buffer, for a handshake
# frame or for the wire form of the next frame. What the take says to the
# wait is its outcome and nothing else.
type Take is Data:
  HandshakeRefused{}
  FrameRefused{}
  BufferMade{}
  NothingQueued{}

def taken(take: Take) -> Happening:
  match take:
    case HandshakeRefused{}: Refused{Writes{}}
    case FrameRefused{}: Refused{Writes{}}
    case BufferMade{}: Ended{Writes{}}
    case NothingQueued{}: Ended{Writes{}}

type RefusedTake is Data:
  AtHandshake{}
  AtFrame{}

def refused_take(take: RefusedTake) -> Take:
  match take:
    case AtHandshake{}: HandshakeRefused{}
    case AtFrame{}: FrameRefused{}

def retaken(takes: List<&2, RefusedTake>, rest: List<&2, Happening>) -> List<&2, Happening>:
  match takes:
    case Nil{}: rest
    case take <> more: taken(refused_take(take)) <> retaken(more, rest)

# Output that never fits runs its patience out, however often the Host
# offers the take again before and after the boundary.
law a_take_that_stays_refused_runs_out:
  for +mark: Mark
  for +first: RefusedTake
  for +before: List<&2, RefusedTake>
  for +after: List<&2, RefusedTake>
  {follow_all(retaken(before, Measured{} <> retaken(after, Nil{})), follow(mark, Writes{}, taken(refused_take(first))), Writes{}) == Through{} : Mark}

# A take that makes its buffer, or finds nothing that needs one, ends the wait.
law a_take_that_is_served_ends_its_wait:
  for +mark: Mark
  {follow(mark, Writes{}, taken(BufferMade{})) == Clear{} : Mark}

law an_empty_take_ends_its_wait:
  for +mark: Mark
  {follow(mark, Writes{}, taken(NothingQueued{})) == Clear{} : Mark}

# The Host offers held input again at a pace while it holds any, whether or
# not its limit still refuses. `Untimed` is no time, `At` a time to wake at,
# and `Due` a drain owed now.
type Offer is Data:
  Untimed{}
  At{due: Nat}
  Due{}

def reached(is_reached: Bool, due: Nat) -> Offer:
  match is_reached:
    case True{}: Due{}
    case False{}: At{due}

def offer_after(held: Bool, offer: Offer, now: Nat, pace: Nat) -> Offer:
  match held offer:
    case False{} _: Untimed{}
    case True{} Untimed{}: At{Nat.add(now, pace)}
    case True{} At{+due}: reached(Nat.is_le(due, now), due)
    case True{} Due{}: Due{}

def has_time(offer: Offer) -> Bool:
  match offer:
    case Untimed{}: False{}
    case At{_}: True{}
    case Due{}: True{}

# Held input is never left without a time to be offered again.
law held_input_always_has_a_time:
  for +offer: Offer
  for +now: Nat
  for +pace: Nat
  {has_time(offer_after(True{}, offer, now, pace)) == True{} : Bool}

# Once a wait runs out, the Host owes an ending. A drain first offers held
# input once more, and then ends a session unless an action is queued that
# may be an offer its embedder has not made. A dial is no such action: it
# waits for the same memory.
type Queued is Data:
  DialQueued{}
  EffectQueued{}

type Ending is Data:
  NoEnding{}
  EndOwed{}
  EndOffered{}
  Writing{}
  Delivered{}
  WriterTurn{}

type Drained is Data:
  Kept{ending: Ending}
  EndedOne{}

def dials(count: Nat) -> List<&2, Queued>:
  match count:
    case 0n: Nil{}
    case 1n+more: DialQueued{} <> dials(more)

def then_queued(+before: List<&2, Queued>, after: List<&2, Queued>) -> List<&2, Queued>:
  match before:
    case Nil{}: after
    case action <> rest: action <> then_queued(rest, after)

def only_dials(+queue: List<&2, Queued>) -> Bool:
  match queue:
    case Nil{}: True{}
    case DialQueued{} <> rest: only_dials(rest)
    case EffectQueued{} <> rest: False{}

def settle(quiet: Bool, ending: Ending) -> Drained:
  match quiet:
    case True{}: EndedOne{}
    case False{}: Kept{ending}

# A sealed write runs after the embedder has collected its batch. Peeking
# leaves the boundary in place. Delivery starts an untimed writer turn.
def writer(+quiet: Bool, +take: Bool) -> Drained:
  match quiet take:
    case True{} True{}: Kept{Delivered{}}
    case _ _: Kept{Writing{}}

# One drain. `takes` says a session took the offer of its held input.
def drain(ending: Ending, takes: Bool, queue: List<&2, Queued>) -> Drained:
  match ending takes:
    case NoEnding{} _: Kept{NoEnding{}}
    case EndOwed{} True{}: Kept{EndOffered{}}
    case EndOwed{} False{}: settle(only_dials(queue), EndOwed{})
    case EndOffered{} _: settle(only_dials(queue), EndOffered{})
    case Writing{} _: writer(only_dials(queue), True{})
    case Delivered{} _: Kept{Delivered{}}
    case WriterTurn{} _: Kept{WriterTurn{}}

def drain_again(drained: Drained, takes: Bool, queue: List<&2, Queued>) -> Drained:
  match drained:
    case Kept{ending}: drain(ending, takes, queue)
    case EndedOne{}: EndedOne{}

def is_kept(drained: Drained) -> Bool:
  match drained:
    case Kept{_}: True{}
    case EndedOne{}: False{}

law peeking_never_consumes_a_write_boundary:
  for +queue: List<&2, Queued>
  {writer(only_dials(queue), False{}) == Kept{Writing{}} : Drained}

law a_final_write_gets_one_turn_past_dials:
  for +count: Nat
  for +takes: Bool
  {drain(Writing{}, takes, dials(count)) == Kept{Delivered{}} : Drained}

# Neither a competing drain nor the writer's failure to run can
# change the deadline. Only a clock reading can spend this turn.
def writer_time(+ending: Ending, +elapsed: Bool) -> Ending:
  match ending elapsed:
    case Delivered{} _: WriterTurn{}
    case WriterTurn{} True{}: EndOffered{}
    case _ _: ending

law delivery_delay_cannot_spend_the_writers_turn:
  for +elapsed: Bool
  for +takes: Bool
  for +queue: List<&2, Queued>
  {drain(writer_time(Delivered{}, elapsed), takes, queue) == Kept{WriterTurn{}} : Drained}

law a_drain_cannot_spend_the_writers_turn:
  for +takes: Bool
  for +queue: List<&2, Queued>
  {drain(writer_time(WriterTurn{}, False{}), takes, queue) == Kept{WriterTurn{}} : Drained}

law a_missing_writer_cannot_block_an_ending:
  for +takes: Bool
  for +count: Nat
  {drain(writer_time(WriterTurn{}, True{}), takes, dials(count)) == EndedOne{} : Drained}

# An ending owed for input is made by the second drain when nothing but dials is
# queued, however many, and whether or not held input took its offer.
law an_ending_owed_is_made_by_the_second_drain_past_any_dials:
  for +first_takes: Bool
  for +later_takes: Bool
  for +first: Nat
  for +later: Nat
  {drain_again(drain(EndOwed{}, first_takes, dials(first)), later_takes, dials(later)) == EndedOne{} : Drained}

# No session is ended while an action other than a dial is queued.
law no_session_ends_ahead_of_a_queued_effect:
  for +ending: Ending
  for +takes: Bool
  for +count: Nat
  for +rest: List<&2, Queued>
  {is_kept(drain(ending, takes, then_queued(dials(count), EffectQueued{} <> rest))) == True{} : Bool}

# A Host that owes no ending ends no session.
law nothing_owed_ends_no_session:
  for +takes: Bool
  for +queue: List<&2, Queued>
  {drain(NoEnding{}, takes, queue) == Kept{NoEnding{}} : Drained}

# A saved slot may now be past the end or name an entirely different
# action. Only a live effect at that slot can settle the question early.
def hinted(+queue: List<&2, Queued>, +slot: Nat) -> Bool:
  match queue slot:
    case Nil{} _: False{}
    case DialQueued{} <> _ 0n: False{}
    case EffectQueued{} <> _ 0n: True{}
    case _ <> rest 1n+more: hinted(rest, more)

def checked(+found: Bool, fallback: Bool) -> Bool:
  match found:
    case True{}: False{}
    case False{}: fallback

law any_hint_agrees_with_a_full_scan:
  for +queue: List<&2, Queued>
  for +slot: Nat
  {checked(hinted(queue, slot), only_dials(queue)) == only_dials(queue) : Bool}

# One bit per slot, true only for a live session with a measured wait.
# A final offer can move the cursor or retire its session. Split the slots
# at any cursor, including either end, and search the suffix first.
def search(+slots: List<&2, Bool>, fallback: Bool) -> Bool:
  match slots:
    case Nil{}: fallback
    case True{} <> _: True{}
    case False{} <> rest: search(rest, fallback)

def after_offer(+before: List<&2, Bool>, +after: List<&2, Bool>) -> Bool:
  search(after, search(before, False{}))

law a_final_offer_cannot_hide_a_wait:
  for +before: List<&2, Bool>
  for +after: List<&2, Bool>
  {after_offer(before, after) == search(before, search(after, False{})) : Bool}
