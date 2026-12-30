import Base
import ./LAWS.bend as L

law a_buffer_wait_ends_when_made:
  for +stalls: List<&2, L.Stall>
  {L.run(L.stalled(stalls, L.BufferMade{} <> Nil{}), L.BufferSince{}) == L.Idle{} : L.Wait}

law a_measured_buffer_wait_ends_when_made:
  for +stalls: List<&2, L.Stall>
  {L.run(L.stalled(stalls, L.BufferMade{} <> Nil{}), L.BufferThrough{}) == L.Idle{} : L.Wait}

def a_measured_buffer_wait_ends_when_made(stalls):
  match stalls:
    case Nil{}: {==}
    case L.Again{} <> more: a_measured_buffer_wait_ends_when_made(more)
    case L.Boundary{} <> more: a_measured_buffer_wait_ends_when_made(more)

def a_buffer_wait_ends_when_made(stalls):
  match stalls:
    case Nil{}: {==}
    case L.Again{} <> more: a_buffer_wait_ends_when_made(more)
    case L.Boundary{} <> more: a_measured_buffer_wait_ends_when_made(more)

def L.a_buffer_made_ends_the_wait_it_began(stalls):
  match stalls:
    case Nil{}: {==}
    case L.Again{} <> more: a_buffer_wait_ends_when_made(more)
    case L.Boundary{} <> more: L.a_buffer_made_ends_the_wait_it_began(more)

def L.a_frame_read_ends_every_wait(wait):
  match wait:
    case L.Idle{}: {==}
    case L.BufferSince{}: {==}
    case L.BufferThrough{}: {==}
    case L.InputSince{}: {==}
    case L.InputThrough{}: {==}

law measured_input_waits_past_a_buffer:
  for +stalls: List<&2, L.Stall>
  {L.waits(L.run(L.stalled(stalls, L.BufferMade{} <> Nil{}), L.InputThrough{})) == True{} : Bool}

def measured_input_waits_past_a_buffer(stalls):
  match stalls:
    case Nil{}: {==}
    case L.Again{} <> more: measured_input_waits_past_a_buffer(more)
    case L.Boundary{} <> more: measured_input_waits_past_a_buffer(more)

law new_input_waits_past_a_buffer:
  for +stalls: List<&2, L.Stall>
  {L.waits(L.run(L.stalled(stalls, L.BufferMade{} <> Nil{}), L.InputSince{})) == True{} : Bool}

def new_input_waits_past_a_buffer(stalls):
  match stalls:
    case Nil{}: {==}
    case L.Again{} <> more: new_input_waits_past_a_buffer(more)
    case L.Boundary{} <> more: measured_input_waits_past_a_buffer(more)

def L.refused_input_waits_past_a_buffer(wait, stalls):
  match wait:
    case L.Idle{}: new_input_waits_past_a_buffer(stalls)
    case L.BufferSince{}: new_input_waits_past_a_buffer(stalls)
    case L.BufferThrough{}: measured_input_waits_past_a_buffer(stalls)
    case L.InputSince{}: new_input_waits_past_a_buffer(stalls)
    case L.InputThrough{}: measured_input_waits_past_a_buffer(stalls)

law a_measured_buffer_wait_stays_due:
  for +after: List<&2, L.Refusal>
  {L.due(L.run(L.refused(after, Nil{}), L.BufferThrough{})) == True{} : Bool}

law a_measured_input_wait_stays_due:
  for +after: List<&2, L.Refusal>
  {L.due(L.run(L.refused(after, Nil{}), L.InputThrough{})) == True{} : Bool}

def a_measured_input_wait_stays_due(after):
  match after:
    case Nil{}: {==}
    case L.OfInput{} <> more: a_measured_input_wait_stays_due(more)
    case L.OfBuffer{} <> more: a_measured_input_wait_stays_due(more)

def a_measured_buffer_wait_stays_due(after):
  match after:
    case Nil{}: {==}
    case L.OfInput{} <> more: a_measured_input_wait_stays_due(more)
    case L.OfBuffer{} <> more: a_measured_buffer_wait_stays_due(more)

law an_input_wait_runs_out:
  for +before: List<&2, L.Refusal>
  for +after: List<&2, L.Refusal>
  {L.due(L.run(L.refused(before, L.Measured{} <> L.refused(after, Nil{})), L.InputSince{})) == True{} : Bool}

def an_input_wait_runs_out(before, after):
  match before:
    case Nil{}: a_measured_input_wait_stays_due(after)
    case L.OfInput{} <> more: an_input_wait_runs_out(more, after)
    case L.OfBuffer{} <> more: an_input_wait_runs_out(more, after)

law a_measured_input_wait_runs_out:
  for +before: List<&2, L.Refusal>
  for +after: List<&2, L.Refusal>
  {L.due(L.run(L.refused(before, L.Measured{} <> L.refused(after, Nil{})), L.InputThrough{})) == True{} : Bool}

def a_measured_input_wait_runs_out(before, after):
  match before:
    case Nil{}: a_measured_input_wait_stays_due(after)
    case L.OfInput{} <> more: a_measured_input_wait_runs_out(more, after)
    case L.OfBuffer{} <> more: a_measured_input_wait_runs_out(more, after)

law a_buffer_wait_runs_out:
  for +before: List<&2, L.Refusal>
  for +after: List<&2, L.Refusal>
  {L.due(L.run(L.refused(before, L.Measured{} <> L.refused(after, Nil{})), L.BufferSince{})) == True{} : Bool}

def a_buffer_wait_runs_out(before, after):
  match before:
    case Nil{}: a_measured_buffer_wait_stays_due(after)
    case L.OfInput{} <> more: an_input_wait_runs_out(more, after)
    case L.OfBuffer{} <> more: a_buffer_wait_runs_out(more, after)

law a_measured_buffer_wait_runs_out:
  for +before: List<&2, L.Refusal>
  for +after: List<&2, L.Refusal>
  {L.due(L.run(L.refused(before, L.Measured{} <> L.refused(after, Nil{})), L.BufferThrough{})) == True{} : Bool}

def a_measured_buffer_wait_runs_out(before, after):
  match before:
    case Nil{}: a_measured_buffer_wait_stays_due(after)
    case L.OfInput{} <> more: a_measured_input_wait_runs_out(more, after)
    case L.OfBuffer{} <> more: a_measured_buffer_wait_runs_out(more, after)

def L.a_wait_refused_again_still_runs_out(wait, first, before, after):
  match wait first:
    case L.Idle{} L.OfInput{}: an_input_wait_runs_out(before, after)
    case L.Idle{} L.OfBuffer{}: a_buffer_wait_runs_out(before, after)
    case L.BufferSince{} L.OfInput{}: an_input_wait_runs_out(before, after)
    case L.BufferSince{} L.OfBuffer{}: a_buffer_wait_runs_out(before, after)
    case L.BufferThrough{} L.OfInput{}: a_measured_input_wait_runs_out(before, after)
    case L.BufferThrough{} L.OfBuffer{}: a_measured_buffer_wait_runs_out(before, after)
    case L.InputSince{} L.OfInput{}: an_input_wait_runs_out(before, after)
    case L.InputSince{} L.OfBuffer{}: an_input_wait_runs_out(before, after)
    case L.InputThrough{} L.OfInput{}: a_measured_input_wait_runs_out(before, after)
    case L.InputThrough{} L.OfBuffer{}: a_measured_input_wait_runs_out(before, after)

# A wait no boundary has measured.
type Young is Data:
  Not{}
  ForBuffer{}
  ForInput{}

def young(of: Young) -> L.Wait:
  match of:
    case Not{}: L.Idle{}
    case ForBuffer{}: L.BufferSince{}
    case ForInput{}: L.InputSince{}

law a_young_wait_is_not_due:
  for +events: List<&2, L.Within>
  for +of: Young
  {L.due(L.run(L.within(events), young(of))) == False{} : Bool}

def a_young_wait_is_not_due(events, of):
  match events of:
    case Nil{} Not{}: {==}
    case Nil{} ForBuffer{}: {==}
    case Nil{} ForInput{}: {==}
    case L.Refused{L.OfInput{}} <> more Not{}: a_young_wait_is_not_due(more, ForInput{})
    case L.Refused{L.OfBuffer{}} <> more Not{}: a_young_wait_is_not_due(more, ForBuffer{})
    case L.Read{} <> more Not{}: a_young_wait_is_not_due(more, Not{})
    case L.Made{} <> more Not{}: a_young_wait_is_not_due(more, Not{})
    case L.Refused{L.OfInput{}} <> more ForBuffer{}: a_young_wait_is_not_due(more, ForInput{})
    case L.Refused{L.OfBuffer{}} <> more ForBuffer{}: a_young_wait_is_not_due(more, ForBuffer{})
    case L.Read{} <> more ForBuffer{}: a_young_wait_is_not_due(more, Not{})
    case L.Made{} <> more ForBuffer{}: a_young_wait_is_not_due(more, Not{})
    case L.Refused{L.OfInput{}} <> more ForInput{}: a_young_wait_is_not_due(more, ForInput{})
    case L.Refused{L.OfBuffer{}} <> more ForInput{}: a_young_wait_is_not_due(more, ForInput{})
    case L.Read{} <> more ForInput{}: a_young_wait_is_not_due(more, Not{})
    case L.Made{} <> more ForInput{}: a_young_wait_is_not_due(more, ForInput{})

def L.no_wait_runs_out_within_a_patience(events):
  a_young_wait_is_not_due(events, Not{})

def L.an_end_leaves_no_wait_due(wait):
  match wait:
    case L.Idle{}: {==}
    case L.BufferSince{}: {==}
    case L.BufferThrough{}: {==}
    case L.InputSince{}: {==}
    case L.InputThrough{}: {==}

law a_reached_time_is_a_time:
  for +is_reached: Bool
  for +due: Nat
  {L.has_time(L.reached(is_reached, due)) == True{} : Bool}

def a_reached_time_is_a_time(is_reached, due):
  match is_reached:
    case True{}: {==}
    case False{}: {==}

def L.held_input_always_has_a_time(offer, now, pace):
  match offer:
    case L.Untimed{}: {==}
    case L.At{+due}: a_reached_time_is_a_time(Nat.is_le(due, now), due)
    case L.Due{}: {==}
