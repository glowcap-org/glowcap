import Base
import ./LAWS.bend as L

def L.a_told_session_stays_told(events):
  match events:
    case Nil{}: {==}
    case _ <> rest: L.a_told_session_stays_told(rest)

def L.an_ended_wire_stays_ended(events):
  match events:
    case Nil{}: {==}
    case _ <> rest: L.an_ended_wire_stays_ended(rest)

law reading_reads_the_abort:
  for +count: Nat
  for +rest: List<&2, L.WireEvent>
  {L.run(L.lost(count, L.PartnerAbort{} <> rest), L.Reading{}) == L.Told{} : L.Wire}

def reading_reads_the_abort(count, rest):
  match count:
    case 0n: L.a_told_session_stays_told(rest)
    case 1n+more: reading_reads_the_abort(more, rest)

def L.an_abort_behind_any_lost_writes_ends_the_session(count, rest):
  match count:
    case 0n: L.a_told_session_stays_told(rest)
    case 1n+more: reading_reads_the_abort(more, rest)

law reading_ends_by_its_close_time:
  for +count: Nat
  for +rest: List<&2, L.WireEvent>
  {L.run(L.lost(count, L.CloseTimeUp{} <> rest), L.Reading{}) == L.Ended{} : L.Wire}

def reading_ends_by_its_close_time(count, rest):
  match count:
    case 0n: L.an_ended_wire_stays_ended(rest)
    case 1n+more: reading_ends_by_its_close_time(more, rest)

def L.a_wire_that_lost_a_write_ends_by_its_close_time(count, rest):
  reading_ends_by_its_close_time(count, rest)

law reading_ends_at_its_stream_end:
  for +count: Nat
  for +rest: List<&2, L.WireEvent>
  {L.run(L.lost(count, L.StreamEnd{} <> rest), L.Reading{}) == L.Ended{} : L.Wire}

def reading_ends_at_its_stream_end(count, rest):
  match count:
    case 0n: L.an_ended_wire_stays_ended(rest)
    case 1n+more: reading_ends_at_its_stream_end(more, rest)

def L.a_wire_that_lost_a_write_ends_at_its_stream_end(count, rest):
  reading_ends_at_its_stream_end(count, rest)
