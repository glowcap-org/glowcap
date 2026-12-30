import Base

# One wire after its session is open. A write can be lost because the
# partner closed first, and the partner's abort can still be waiting to be
# read. The close time starts at the first lost write.
type WireEvent is Data:
  WriteLost{}
  PartnerAbort{}
  StreamEnd{}
  CloseTimeUp{}
  ReadFailed{}

# What a wire's close reports to its session.
type Cause is Data:
  Clean{}
  LostWrite{}
  FailedRead{}

type Wire is Data:
  Open{}
  Reading{}
  Told{}
  Ended{cause: Cause}

def step(wire: Wire, event: WireEvent) -> Wire:
  match wire event:
    case Open{} WriteLost{}: Reading{}
    case Open{} PartnerAbort{}: Told{}
    case Open{} StreamEnd{}: Ended{Clean{}}
    case Open{} CloseTimeUp{}: Open{}
    case Open{} ReadFailed{}: Ended{FailedRead{}}
    case Reading{} WriteLost{}: Reading{}
    case Reading{} PartnerAbort{}: Told{}
    case Reading{} StreamEnd{}: Ended{LostWrite{}}
    case Reading{} CloseTimeUp{}: Ended{LostWrite{}}
    case Reading{} ReadFailed{}: Ended{LostWrite{}}
    case Told{} _: Told{}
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

law an_abort_behind_any_lost_writes_ends_the_session:
  for +count: Nat
  for +rest: List<&2, WireEvent>
  {run(lost(count, PartnerAbort{} <> rest), Open{}) == Told{} : Wire}

# The lost write came first, so it is the cause whichever way the wire then
# closes, and nothing later changes what was reported.
law a_wire_that_lost_a_write_reports_it_however_it_closes:
  for +count: Nat
  for +how: Closing
  for +rest: List<&2, WireEvent>
  {run(lost(1n+count, closing(how) <> rest), Open{}) == Ended{LostWrite{}} : Wire}

law a_told_session_stays_told:
  for +events: List<&2, WireEvent>
  {run(events, Told{}) == Told{} : Wire}

law an_ended_wire_keeps_its_cause:
  for +cause: Cause
  for +events: List<&2, WireEvent>
  {run(events, Ended{cause}) == Ended{cause} : Wire}
