import Base
import ./LAWS.bend as L

def L.an_ended_wire_keeps_its_cause(cause, events):
  match events:
    case Nil{}: {==}
    case _ <> rest: L.an_ended_wire_keeps_its_cause(cause, rest)

law reading_reads_the_abort:
  for +count: Nat
  for +rest: List<&2, L.WireEvent>
  {L.run(L.lost(count, L.PartnerAbort{} <> rest), L.Reading{}) == L.Ended{L.PartnerSaid{}} : L.Wire}

def reading_reads_the_abort(count, rest):
  match count:
    case 0n: L.an_ended_wire_keeps_its_cause(L.PartnerSaid{}, rest)
    case 1n+more: reading_reads_the_abort(more, rest)

def L.an_abort_behind_any_lost_writes_is_what_the_close_reports(count, rest):
  match count:
    case 0n: L.an_ended_wire_keeps_its_cause(L.PartnerSaid{}, rest)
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

def L.a_wire_that_waits_for_room_closes_clean_once_there_is_room(rest):
  L.an_ended_wire_keeps_its_cause(L.Clean{}, rest)

def L.a_wire_that_waits_for_room_closes_at_its_close_time(rest):
  L.an_ended_wire_keeps_its_cause(L.TimedOut{}, rest)

def L.a_close_time_that_runs_keeps_running(wire, event):
  match wire event:
    case L.Open{} _: {==}
    case L.Reading{} L.WriteLost{}: {==}
    case L.Reading{} L.PartnerAbort{}: {==}
    case L.Reading{} L.StreamEnd{}: {==}
    case L.Reading{} L.StreamEndOwed{}: {==}
    case L.Reading{} L.RoomFound{}: {==}
    case L.Reading{} L.CloseTimeUp{}: {==}
    case L.Reading{} L.ReadFailed{}: {==}
    case L.Waiting{} L.WriteLost{}: {==}
    case L.Waiting{} L.PartnerAbort{}: {==}
    case L.Waiting{} L.StreamEnd{}: {==}
    case L.Waiting{} L.StreamEndOwed{}: {==}
    case L.Waiting{} L.RoomFound{}: {==}
    case L.Waiting{} L.CloseTimeUp{}: {==}
    case L.Waiting{} L.ReadFailed{}: {==}
    case L.Ended{cause} _: {==}

def L.a_wire_whose_close_time_is_up_has_ended(wire):
  match wire:
    case L.Open{}: {==}
    case L.Reading{}: {==}
    case L.Waiting{}: {==}
    case L.Ended{cause}: {==}
