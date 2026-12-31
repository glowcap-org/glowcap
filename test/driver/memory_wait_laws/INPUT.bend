import Base

# Admission at the memory gate, after the ordinary lifecycle checks.
# The list contains registered session identities. Passing this gate
# does not predict whether later setup will succeed.
def register(+refusing: Bool, id: Nat, sessions: List<&2, Nat>) -> List<&2, Nat>:
  match refusing:
    case True{}: sessions
    case False{}: id <> sessions

def attempts(n: Nat, +id: Nat, sessions: List<&2, Nat>) -> List<&2, Nat>:
  match n:
    case 0n: sessions
    case 1n+m: attempts(m, id, register(True{}, id, sessions))

law refused_opens_leave_the_registry_untouched:
  for +n: Nat
  for +id: Nat
  for +sessions: List<&2, Nat>
  {attempts(n, id, sessions) == sessions : List<&2, Nat>}

law reopening_after_relief_registers_once:
  for +n: Nat
  for +id: Nat
  for +sessions: List<&2, Nat>
  {register(False{}, id, attempts(n, id, sessions)) == id <> sessions : List<&2, Nat>}

# sortUnderLimit, once suffix reservation and placement are known.
# Started includes an answer to work the Host initiated. A release
# uses the freeing band. It can still fail inside the allocator.
type Frame is Data:
  NewCall{}
  Started{}
  Release{}

type Action is Data:
  Hold{}
  Apply{}
  Freeing{}
  Retry{}

def available(+room: Bool) -> Action:
  match room:
    case True{}: Apply{}
    case False{}: Hold{}

# Room is measured before reserving the suffix. Fits includes that
# reservation. A reply can lose its place even when there was room.
def place(+fits: Bool) -> Action:
  match fits:
    case True{}: Apply{}
    case False{}: Retry{}

def sort(+room: Bool, +frame: Frame, +floor: Bool, +fits: Bool) -> Action:
  match room frame:
    case True{} Release{}:
      match fits:
        case True{}: Apply{}
        case False{}: Freeing{}
    case True{} _: place(fits)
    case False{} Release{}: Freeing{}
    case False{} Started{}: place(fits)
    case False{} NewCall{}: available(Bool.and(floor, fits))

def allowed(+fits: Bool, +floor: Bool) -> Action:
  match fits floor:
    case True{} True{}: Apply{}
    case _ _: Hold{}

law a_floor_allows_a_call_only_when_it_fits:
  for +floor: Bool
  for +fits: Bool
  {sort(False{}, NewCall{}, floor, fits) == allowed(fits, floor) : Action}

law a_release_never_queues_behind_the_soft_limit:
  for +floor: Bool
  for +fits: Bool
  {sort(False{}, Release{}, floor, fits) == Freeing{} : Action}

# A retained front owns every byte behind it. Retry decisions are
# independent of the encoding and the number of records in the tail.
type Stream is Data:
  Pending{front: Nat, tail: List<&2, Nat>}
  Served{front: Nat, tail: List<&2, Nat>}

def apply(+stream: Stream, +action: Action) -> Stream:
  match stream action:
    case Pending{_, _} Hold{}: stream
    case Pending{_, _} Retry{}: stream
    case Pending{front, tail} _: Served{front, tail}
    case _ _: stream

def run(events: List<&2, Action>, stream: Stream) -> Stream:
  match events:
    case Nil{}: stream
    case event <> rest: run(rest, apply(stream, event))

def held(n: Nat, rest: List<&2, Action>) -> List<&2, Action>:
  match n:
    case 0n: rest
    case 1n+m: Hold{} <> held(m, rest)

law refused_records_stay_whole_and_in_order:
  for +n: Nat
  for +front: Nat
  for +tail: List<&2, Nat>
  {run(held(n, Nil{}), Pending{front, tail}) == Pending{front, tail} : Stream}

law the_first_success_consumes_only_the_front:
  for +n: Nat
  for +front: Nat
  for +tail: List<&2, Nat>
  for +floor: Bool
  {run(held(n, [sort(True{}, NewCall{}, floor, True{})]), Pending{front, tail}) == Served{front, tail} : Stream}

law an_accepted_call_never_waits_for_a_floor:
  for +front: Nat
  for +tail: List<&2, Nat>
  for +floor: Bool
  {apply(Pending{front, tail}, sort(False{}, Started{}, floor, True{})) == Served{front, tail} : Stream}

law a_started_frame_waits_intact_for_placement:
  for +room: Bool
  for +front: Nat
  for +tail: List<&2, Nat>
  for +floor: Bool
  {apply(Pending{front, tail}, sort(room, Started{}, floor, False{})) == Pending{front, tail} : Stream}

law a_suffix_can_force_a_retry_even_below_soft:
  for +floor: Bool
  {sort(True{}, NewCall{}, floor, False{}) == Retry{} : Action}

law a_release_does_not_need_room_for_a_reply:
  for +room: Bool
  for +floor: Bool
  {sort(room, Release{}, floor, False{}) == Freeing{} : Action}

# At EOF a memory retry cannot renew the transport's close deadline.
# Each attempt here is before the deadline with input still refused.
type Closing is Data:
  Waiting{deadline: Nat}
  Closed{}
  TimedOut{}

def poll(+wire: Closing, +drained: Bool, +expired: Bool) -> Closing:
  match wire drained expired:
    case Waiting{_} True{} _: Closed{}
    case Waiting{_} False{} True{}: TimedOut{}
    case _ _ _: wire

def retries(n: Nat, wire: Closing) -> Closing:
  match n:
    case 0n: wire
    case 1n+m: retries(m, poll(wire, False{}, False{}))

law memory_retries_preserve_the_close_deadline:
  for +n: Nat
  for +deadline: Nat
  {retries(n, Waiting{deadline}) == Waiting{deadline} : Closing}

law a_still_blocked_wire_times_out:
  for +n: Nat
  for +deadline: Nat
  {poll(retries(n, Waiting{deadline}), False{}, True{}) == TimedOut{} : Closing}

law relief_before_the_deadline_closes_cleanly:
  for +n: Nat
  for +deadline: Nat
  {poll(retries(n, Waiting{deadline}), True{}, False{}) == Closed{} : Closing}
