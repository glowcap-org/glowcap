import Base

# One session's wait for the Host's memory. A wait begins when memory refuses
# the session's input, or a buffer the Host needs to move its bytes. The Host
# measures waits in whole patiences: a wait that began before one boundary and
# still stands at the next has outlasted a patience, and only then may the
# Host end a session for it.
type Wait is Data:
  Idle{}
  BufferSince{}
  BufferThrough{}
  InputSince{}
  InputThrough{}

type Happening is Data:
  InputRefused{}
  BufferRefused{}
  FrameRead{}
  BufferMade{}
  Measured{}
  Restarted{}

def step(wait: Wait, event: Happening) -> Wait:
  match wait event:
    case Idle{} InputRefused{}: InputSince{}
    case Idle{} BufferRefused{}: BufferSince{}
    case Idle{} FrameRead{}: Idle{}
    case Idle{} BufferMade{}: Idle{}
    case Idle{} Measured{}: Idle{}
    case Idle{} Restarted{}: Idle{}
    case BufferSince{} InputRefused{}: InputSince{}
    case BufferSince{} BufferRefused{}: BufferSince{}
    case BufferSince{} FrameRead{}: Idle{}
    case BufferSince{} BufferMade{}: Idle{}
    case BufferSince{} Measured{}: BufferThrough{}
    case BufferSince{} Restarted{}: BufferSince{}
    case BufferThrough{} InputRefused{}: InputThrough{}
    case BufferThrough{} BufferRefused{}: BufferThrough{}
    case BufferThrough{} FrameRead{}: Idle{}
    case BufferThrough{} BufferMade{}: Idle{}
    case BufferThrough{} Measured{}: BufferThrough{}
    case BufferThrough{} Restarted{}: Idle{}
    case InputSince{} InputRefused{}: InputSince{}
    case InputSince{} BufferRefused{}: InputSince{}
    case InputSince{} FrameRead{}: Idle{}
    case InputSince{} BufferMade{}: InputSince{}
    case InputSince{} Measured{}: InputThrough{}
    case InputSince{} Restarted{}: InputSince{}
    case InputThrough{} InputRefused{}: InputThrough{}
    case InputThrough{} BufferRefused{}: InputThrough{}
    case InputThrough{} FrameRead{}: Idle{}
    case InputThrough{} BufferMade{}: InputThrough{}
    case InputThrough{} Measured{}: InputThrough{}
    case InputThrough{} Restarted{}: Idle{}

def run(events: List<&2, Happening>, wait: Wait) -> Wait:
  match events:
    case Nil{}: wait
    case event <> rest: run(rest, step(wait, event))

def waits(wait: Wait) -> Bool:
  match wait:
    case Idle{}: False{}
    case BufferSince{}: True{}
    case BufferThrough{}: True{}
    case InputSince{}: True{}
    case InputThrough{}: True{}

# Whether the wait has outlasted a patience, so the Host may end a session.
def due(wait: Wait) -> Bool:
  match wait:
    case Idle{}: False{}
    case BufferSince{}: False{}
    case BufferThrough{}: True{}
    case InputSince{}: False{}
    case InputThrough{}: True{}

# What a session that waits for a buffer sees until the buffer is made: the
# same refusal at each retry, and patience boundaries.
type Stall is Data:
  Again{}
  Boundary{}

def stalled(stalls: List<&2, Stall>, rest: List<&2, Happening>) -> List<&2, Happening>:
  match stalls:
    case Nil{}: rest
    case Again{} <> more: BufferRefused{} <> stalled(more, rest)
    case Boundary{} <> more: Measured{} <> stalled(more, rest)

# A refusal of either kind.
type Refusal is Data:
  OfInput{}
  OfBuffer{}

def refusal(of: Refusal) -> Happening:
  match of:
    case OfInput{}: InputRefused{}
    case OfBuffer{}: BufferRefused{}

def refused(refusals: List<&2, Refusal>, rest: List<&2, Happening>) -> List<&2, Happening>:
  match refusals:
    case Nil{}: rest
    case of <> more: refusal(of) <> refused(more, rest)

# Everything that can happen to a session between two patience boundaries.
type Within is Data:
  Refused{of: Refusal}
  Read{}
  Made{}

def within(events: List<&2, Within>) -> List<&2, Happening>:
  match events:
    case Nil{}: Nil{}
    case Refused{of} <> more: refusal(of) <> within(more)
    case Read{} <> more: FrameRead{} <> within(more)
    case Made{} <> more: BufferMade{} <> within(more)

# A wait for a buffer is over when the buffer is made, however many times the
# buffer was refused first and however long that took.
law a_buffer_made_ends_the_wait_it_began:
  for +stalls: List<&2, Stall>
  {run(stalled(stalls, BufferMade{} <> Nil{}), Idle{}) == Idle{} : Wait}

law a_frame_read_ends_every_wait:
  for +wait: Wait
  {step(wait, FrameRead{}) == Idle{} : Wait}

# Input that memory refused still waits when a buffer is made, so the buffer
# does not stand in for the frame.
law refused_input_waits_past_a_buffer:
  for +wait: Wait
  for +stalls: List<&2, Stall>
  {waits(run(stalled(stalls, BufferMade{} <> Nil{}), step(wait, InputRefused{}))) == True{} : Bool}

# Ending no one would satisfy the laws above. A wait that is refused again,
# any number of times and for either cause, is not started over, so it runs
# out at the boundary after the one it began before.
law a_wait_refused_again_still_runs_out:
  for +wait: Wait
  for +first: Refusal
  for +before: List<&2, Refusal>
  for +after: List<&2, Refusal>
  {due(run(refused(before, Measured{} <> refused(after, Nil{})), step(wait, refusal(first)))) == True{} : Bool}

# No session is ended for a wait younger than a patience.
law no_wait_runs_out_within_a_patience:
  for +events: List<&2, Within>
  {due(run(within(events), Idle{})) == False{} : Bool}

# When the Host ends a session for the waits a boundary measured, no wait is
# due any longer, so one end is not followed by another for the same wait.
law an_end_leaves_no_wait_due:
  for +wait: Wait
  {due(step(wait, Restarted{})) == False{} : Bool}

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
