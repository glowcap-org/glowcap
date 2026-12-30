import Base

# One wire after its session is open. A write can be lost because the
# partner closed first, and the partner's abort can still be waiting to be
# read. A stream can end while the Host has no memory for work it still
# owes the session, and the wire then waits for room. The close time starts
# at the first lost write or at that stream end, whichever is first.
type WireEvent is Data:
  WriteLost{}
  PartnerAbort{}
  StreamEnd{}
  StreamEndOwed{}
  RoomFound{}
  CloseTimeUp{}
  ReadFailed{}

# What a wire's close reports to its session. A partner that aborts says
# why the session ended, and its close reports that and no failure of the
# transport.
type Cause is Data:
  Clean{}
  PartnerSaid{}
  LostWrite{}
  FailedRead{}
  TimedOut{}

type Wire is Data:
  Open{}
  Reading{}
  Waiting{}
  Ended{cause: Cause}

def step(wire: Wire, event: WireEvent) -> Wire:
  match wire event:
    case Open{} WriteLost{}: Reading{}
    case Open{} PartnerAbort{}: Ended{PartnerSaid{}}
    case Open{} StreamEnd{}: Ended{Clean{}}
    case Open{} StreamEndOwed{}: Waiting{}
    case Open{} RoomFound{}: Open{}
    case Open{} CloseTimeUp{}: Open{}
    case Open{} ReadFailed{}: Ended{FailedRead{}}
    case Reading{} WriteLost{}: Reading{}
    case Reading{} PartnerAbort{}: Ended{PartnerSaid{}}
    case Reading{} StreamEnd{}: Ended{LostWrite{}}
    case Reading{} StreamEndOwed{}: Reading{}
    case Reading{} RoomFound{}: Reading{}
    case Reading{} CloseTimeUp{}: Ended{LostWrite{}}
    case Reading{} ReadFailed{}: Ended{LostWrite{}}
    case Waiting{} WriteLost{}: Reading{}
    case Waiting{} PartnerAbort{}: Ended{PartnerSaid{}}
    case Waiting{} StreamEnd{}: Waiting{}
    case Waiting{} StreamEndOwed{}: Waiting{}
    case Waiting{} RoomFound{}: Ended{Clean{}}
    case Waiting{} CloseTimeUp{}: Ended{TimedOut{}}
    case Waiting{} ReadFailed{}: Ended{FailedRead{}}
    case Ended{cause} _: Ended{cause}

def run(events: List<&2, WireEvent>, wire: Wire) -> Wire:
  match events:
    case Nil{}: wire
    case event <> rest: run(rest, step(wire, event))

# `count` lost writes, then `rest`.
def lost(count: Nat, rest: List<&2, WireEvent>) -> List<&2, WireEvent>:
  match count:
    case 0n: rest
    case 1n+more: WriteLost{} <> lost(more, rest)

# Each way a wire closes with no abort read.
type Closing is Data:
  AtStreamEnd{}
  AtCloseTime{}
  AtFailedRead{}

def closing(how: Closing) -> WireEvent:
  match how:
    case AtStreamEnd{}: StreamEnd{}
    case AtCloseTime{}: CloseTimeUp{}
    case AtFailedRead{}: ReadFailed{}

# The partner's abort is the cause however many writes were lost ahead of
# it, so a wire that lost one reports the same as a wire that lost none.
law an_abort_behind_any_lost_writes_is_what_the_close_reports:
  for +count: Nat
  for +rest: List<&2, WireEvent>
  {run(lost(count, PartnerAbort{} <> rest), Open{}) == Ended{PartnerSaid{}} : Wire}

# The lost write came first, so it is the cause whichever way the wire then
# closes, and nothing later changes what was reported.
law a_wire_that_lost_a_write_reports_it_however_it_closes:
  for +count: Nat
  for +how: Closing
  for +rest: List<&2, WireEvent>
  {run(lost(1n+count, closing(how) <> rest), Open{}) == Ended{LostWrite{}} : Wire}

law an_ended_wire_keeps_its_cause:
  for +cause: Cause
  for +events: List<&2, WireEvent>
  {run(events, Ended{cause}) == Ended{cause} : Wire}

# A wire whose close time runs: it lost a write, or waits for room at its
# partner's stream end.
def timed(wire: Wire) -> Bool:
  match wire:
    case Open{}: False{}
    case Reading{}: True{}
    case Waiting{}: True{}
    case Ended{cause}: True{}

def ended(wire: Wire) -> Bool:
  match wire:
    case Open{}: False{}
    case Reading{}: False{}
    case Waiting{}: False{}
    case Ended{cause}: True{}

def then(given: Bool, held: Bool) -> Bool:
  match given:
    case False{}: True{}
    case True{}: held

# The work a stream end left owed leaves once there is room, and the wire
# then closes with nothing lost.
law a_wire_that_waits_for_room_closes_clean_once_there_is_room:
  for +rest: List<&2, WireEvent>
  {run(StreamEndOwed{} <> RoomFound{} <> rest, Open{}) == Ended{Clean{}} : Wire}

law a_wire_that_waits_for_room_closes_at_its_close_time:
  for +rest: List<&2, WireEvent>
  {run(StreamEndOwed{} <> CloseTimeUp{} <> rest, Open{}) == Ended{TimedOut{}} : Wire}

# No event stops a close time that runs, and no wire is open past it. So a
# wire that lost a write or waits for room ends within the time a close has,
# whatever else happens first.
law a_close_time_that_runs_keeps_running:
  for +wire: Wire
  for +event: WireEvent
  {then(timed(wire), timed(step(wire, event))) == True{} : Bool}

law a_wire_whose_close_time_is_up_has_ended:
  for +wire: Wire
  {then(timed(wire), ended(step(wire, CloseTimeUp{}))) == True{} : Bool}
