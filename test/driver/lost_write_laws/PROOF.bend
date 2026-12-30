import Base
import ./LAWS.bend as L

def L.a_told_session_stays_told(events):
  match events:
    case Nil{}: {==}
    case _ <> rest: L.a_told_session_stays_told(rest)

def L.an_ended_wire_keeps_its_cause(cause, events):
  match events:
    case Nil{}: {==}
    case _ <> rest: L.an_ended_wire_keeps_its_cause(cause, rest)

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

law reading_reports_the_lost_write:
  for +count: Nat
  for +how: L.Closing
  for +rest: List<&2, L.WireEvent>
  {L.run(L.lost(count, L.closing(how) <> rest), L.Reading{}) == L.Ended{L.LostWrite{}} : L.Wire}

def reading_reports_the_lost_write(count, how, rest):
  match count how:
    case 0n L.AtStreamEnd{}: L.an_ended_wire_keeps_its_cause(L.LostWrite{}, rest)
    case 0n L.AtCloseTime{}: L.an_ended_wire_keeps_its_cause(L.LostWrite{}, rest)
    case 0n L.AtFailedRead{}: L.an_ended_wire_keeps_its_cause(L.LostWrite{}, rest)
    case 1n+more _: reading_reports_the_lost_write(more, how, rest)

def L.a_wire_that_lost_a_write_reports_it_however_it_closes(count, how, rest):
  reading_reports_the_lost_write(count, how, rest)
