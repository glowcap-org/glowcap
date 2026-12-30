import Base

# One wire after its session is open. A write can be lost because the
# partner closed first, and the partner's abort can still be waiting to be
# read. The close time starts at the first lost write.
type WireEvent is Data:
  WriteLost{}
  PartnerAbort{}
  StreamEnd{}
  CloseTimeUp{}

type Wire is Data:
  Open{}
  Reading{}
  Told{}
  Ended{}

def step(wire: Wire, event: WireEvent) -> Wire:
  match wire event:
    case Open{} WriteLost{}: Reading{}
    case Open{} PartnerAbort{}: Told{}
    case Open{} StreamEnd{}: Ended{}
    case Open{} CloseTimeUp{}: Open{}
    case Reading{} WriteLost{}: Reading{}
    case Reading{} PartnerAbort{}: Told{}
    case Reading{} StreamEnd{}: Ended{}
    case Reading{} CloseTimeUp{}: Ended{}
    case Told{} _: Told{}
    case Ended{} _: Ended{}

def run(events: List<&2, WireEvent>, wire: Wire) -> Wire:
  match events:
    case Nil{}: wire
    case event <> rest: run(rest, step(wire, event))

# `count` lost writes, then `rest`.
def lost(count: Nat, rest: List<&2, WireEvent>) -> List<&2, WireEvent>:
  match count:
    case 0n: rest
    case 1n+more: WriteLost{} <> lost(more, rest)

law an_abort_behind_any_lost_writes_ends_the_session:
  for +count: Nat
  for +rest: List<&2, WireEvent>
  {run(lost(count, PartnerAbort{} <> rest), Open{}) == Told{} : Wire}

law a_wire_that_lost_a_write_ends_by_its_close_time:
  for +count: Nat
  for +rest: List<&2, WireEvent>
  {run(lost(1n+count, CloseTimeUp{} <> rest), Open{}) == Ended{} : Wire}

law a_wire_that_lost_a_write_ends_at_its_stream_end:
  for +count: Nat
  for +rest: List<&2, WireEvent>
  {run(lost(1n+count, StreamEnd{} <> rest), Open{}) == Ended{} : Wire}

law a_told_session_stays_told:
  for +events: List<&2, WireEvent>
  {run(events, Told{}) == Told{} : Wire}

law an_ended_wire_stays_ended:
  for +events: List<&2, WireEvent>
  {run(events, Ended{}) == Ended{} : Wire}
