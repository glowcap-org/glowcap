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
