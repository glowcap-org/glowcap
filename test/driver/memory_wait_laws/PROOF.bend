import Base
import ./LAWS.bend as L

def L.each_cause_is_stepped_by_itself(wait, cause, event):
  match wait cause:
    case L.Waits{_, _, _} L.Input{}: {==}
    case L.Waits{_, _, _} L.Reads{}: {==}
    case L.Waits{_, _, _} L.Writes{}: {==}

def L.an_end_is_the_end_of_its_own_cause(mark, cause):
  match cause:
    case L.Input{}: {==}
    case L.Reads{}: {==}
    case L.Writes{}: {==}

def L.an_end_leaves_every_other_cause(mark, cause, turn):
  match cause turn:
    case L.Input{} L.Next{}: {==}
    case L.Input{} L.Last{}: {==}
    case L.Reads{} L.Next{}: {==}
    case L.Reads{} L.Last{}: {==}
    case L.Writes{} L.Next{}: {==}
    case L.Writes{} L.Last{}: {==}

def L.a_frame_read_ends_the_wait_for_input(mark):
  {==}

def L.a_frame_read_ends_the_wait_for_its_buffer(mark):
  {==}

def L.a_frame_read_leaves_output_waiting(mark):
  {==}

# A cause that is refused, before a boundary has measured it or after.
type Held is Data:
  New{}
  Old{}

def held(as: Held) -> L.Mark:
  match as:
    case New{}: L.Since{}
    case Old{}: L.Through{}

law a_measured_cause_stays_out:
  for +after: List<&2, L.Standing>
  for +cause: L.Cause
  {L.follow_all(L.standing(after, cause, Nil{}), L.Through{}, cause) == L.Through{} : L.Mark}

def a_measured_cause_stays_out(after, cause):
  match after:
    case Nil{}: {==}
    case L.Again{of} <> more:
      match of cause:
        case L.Input{} L.Input{}: a_measured_cause_stays_out(more, L.Input{})
        case L.Input{} L.Reads{}: a_measured_cause_stays_out(more, L.Reads{})
        case L.Input{} L.Writes{}: a_measured_cause_stays_out(more, L.Writes{})
        case L.Reads{} L.Input{}: a_measured_cause_stays_out(more, L.Input{})
        case L.Reads{} L.Reads{}: a_measured_cause_stays_out(more, L.Reads{})
        case L.Reads{} L.Writes{}: a_measured_cause_stays_out(more, L.Writes{})
        case L.Writes{} L.Input{}: a_measured_cause_stays_out(more, L.Input{})
        case L.Writes{} L.Reads{}: a_measured_cause_stays_out(more, L.Reads{})
        case L.Writes{} L.Writes{}: a_measured_cause_stays_out(more, L.Writes{})
    case L.OtherEnded{turn} <> more:
      match turn cause:
        case L.Next{} L.Input{}: a_measured_cause_stays_out(more, L.Input{})
        case L.Next{} L.Reads{}: a_measured_cause_stays_out(more, L.Reads{})
        case L.Next{} L.Writes{}: a_measured_cause_stays_out(more, L.Writes{})
        case L.Last{} L.Input{}: a_measured_cause_stays_out(more, L.Input{})
        case L.Last{} L.Reads{}: a_measured_cause_stays_out(more, L.Reads{})
        case L.Last{} L.Writes{}: a_measured_cause_stays_out(more, L.Writes{})
    case L.Boundary{} <> more: a_measured_cause_stays_out(more, cause)

law a_held_cause_runs_out:
  for +before: List<&2, L.Standing>
  for +as: Held
  for +cause: L.Cause
  for +after: List<&2, L.Standing>
  {L.follow_all(L.standing(before, cause, L.Measured{} <> L.standing(after, cause, Nil{})), held(as), cause) == L.Through{} : L.Mark}

def a_held_cause_runs_out(before, as, cause, after):
  match before:
    case Nil{}:
      match as:
        case New{}: a_measured_cause_stays_out(after, cause)
        case Old{}: a_measured_cause_stays_out(after, cause)
    case L.Again{of} <> more:
      match of as cause:
        case L.Input{} New{} L.Input{}: a_held_cause_runs_out(more, New{}, L.Input{}, after)
        case L.Input{} Old{} L.Input{}: a_held_cause_runs_out(more, Old{}, L.Input{}, after)
        case L.Input{} New{} L.Reads{}: a_held_cause_runs_out(more, New{}, L.Reads{}, after)
        case L.Input{} Old{} L.Reads{}: a_held_cause_runs_out(more, Old{}, L.Reads{}, after)
        case L.Input{} New{} L.Writes{}: a_held_cause_runs_out(more, New{}, L.Writes{}, after)
        case L.Input{} Old{} L.Writes{}: a_held_cause_runs_out(more, Old{}, L.Writes{}, after)
        case L.Reads{} New{} L.Input{}: a_held_cause_runs_out(more, New{}, L.Input{}, after)
        case L.Reads{} Old{} L.Input{}: a_held_cause_runs_out(more, Old{}, L.Input{}, after)
        case L.Reads{} New{} L.Reads{}: a_held_cause_runs_out(more, New{}, L.Reads{}, after)
        case L.Reads{} Old{} L.Reads{}: a_held_cause_runs_out(more, Old{}, L.Reads{}, after)
        case L.Reads{} New{} L.Writes{}: a_held_cause_runs_out(more, New{}, L.Writes{}, after)
        case L.Reads{} Old{} L.Writes{}: a_held_cause_runs_out(more, Old{}, L.Writes{}, after)
        case L.Writes{} New{} L.Input{}: a_held_cause_runs_out(more, New{}, L.Input{}, after)
        case L.Writes{} Old{} L.Input{}: a_held_cause_runs_out(more, Old{}, L.Input{}, after)
        case L.Writes{} New{} L.Reads{}: a_held_cause_runs_out(more, New{}, L.Reads{}, after)
        case L.Writes{} Old{} L.Reads{}: a_held_cause_runs_out(more, Old{}, L.Reads{}, after)
        case L.Writes{} New{} L.Writes{}: a_held_cause_runs_out(more, New{}, L.Writes{}, after)
        case L.Writes{} Old{} L.Writes{}: a_held_cause_runs_out(more, Old{}, L.Writes{}, after)
    case L.OtherEnded{turn} <> more:
      match turn as cause:
        case L.Next{} New{} L.Input{}: a_held_cause_runs_out(more, New{}, L.Input{}, after)
        case L.Next{} Old{} L.Input{}: a_held_cause_runs_out(more, Old{}, L.Input{}, after)
        case L.Next{} New{} L.Reads{}: a_held_cause_runs_out(more, New{}, L.Reads{}, after)
        case L.Next{} Old{} L.Reads{}: a_held_cause_runs_out(more, Old{}, L.Reads{}, after)
        case L.Next{} New{} L.Writes{}: a_held_cause_runs_out(more, New{}, L.Writes{}, after)
        case L.Next{} Old{} L.Writes{}: a_held_cause_runs_out(more, Old{}, L.Writes{}, after)
        case L.Last{} New{} L.Input{}: a_held_cause_runs_out(more, New{}, L.Input{}, after)
        case L.Last{} Old{} L.Input{}: a_held_cause_runs_out(more, Old{}, L.Input{}, after)
        case L.Last{} New{} L.Reads{}: a_held_cause_runs_out(more, New{}, L.Reads{}, after)
        case L.Last{} Old{} L.Reads{}: a_held_cause_runs_out(more, Old{}, L.Reads{}, after)
        case L.Last{} New{} L.Writes{}: a_held_cause_runs_out(more, New{}, L.Writes{}, after)
        case L.Last{} Old{} L.Writes{}: a_held_cause_runs_out(more, Old{}, L.Writes{}, after)
    case L.Boundary{} <> more:
      match as:
        case New{}: a_held_cause_runs_out(more, Old{}, cause, after)
        case Old{}: a_held_cause_runs_out(more, Old{}, cause, after)

def L.a_cause_that_stays_refused_runs_out(mark, cause, before, after):
  match mark cause:
    case L.Clear{} L.Input{}: a_held_cause_runs_out(before, New{}, L.Input{}, after)
    case L.Clear{} L.Reads{}: a_held_cause_runs_out(before, New{}, L.Reads{}, after)
    case L.Clear{} L.Writes{}: a_held_cause_runs_out(before, New{}, L.Writes{}, after)
    case L.Since{} L.Input{}: a_held_cause_runs_out(before, New{}, L.Input{}, after)
    case L.Since{} L.Reads{}: a_held_cause_runs_out(before, New{}, L.Reads{}, after)
    case L.Since{} L.Writes{}: a_held_cause_runs_out(before, New{}, L.Writes{}, after)
    case L.Through{} L.Input{}: a_held_cause_runs_out(before, Old{}, L.Input{}, after)
    case L.Through{} L.Reads{}: a_held_cause_runs_out(before, Old{}, L.Reads{}, after)
    case L.Through{} L.Writes{}: a_held_cause_runs_out(before, Old{}, L.Writes{}, after)

# A cause no boundary has measured.
type Young is Data:
  Not{}
  Yet{}

def young(as: Young) -> L.Mark:
  match as:
    case Not{}: L.Clear{}
    case Yet{}: L.Since{}

law a_young_cause_stays_young:
  for +events: List<&2, L.Within>
  for +as: Young
  for +cause: L.Cause
  {L.out(L.follow_all(L.within(events), young(as), cause)) == False{} : Bool}

def a_young_cause_stays_young(events, as, cause):
  match events:
    case Nil{}:
      match as:
        case Not{}: {==}
        case Yet{}: {==}
    case L.Refuse{of} <> more:
      match of as cause:
        case L.Input{} Not{} L.Input{}: a_young_cause_stays_young(more, Yet{}, L.Input{})
        case L.Input{} Not{} L.Reads{}: a_young_cause_stays_young(more, Not{}, L.Reads{})
        case L.Input{} Not{} L.Writes{}: a_young_cause_stays_young(more, Not{}, L.Writes{})
        case L.Input{} Yet{} L.Input{}: a_young_cause_stays_young(more, Yet{}, L.Input{})
        case L.Input{} Yet{} L.Reads{}: a_young_cause_stays_young(more, Yet{}, L.Reads{})
        case L.Input{} Yet{} L.Writes{}: a_young_cause_stays_young(more, Yet{}, L.Writes{})
        case L.Reads{} Not{} L.Input{}: a_young_cause_stays_young(more, Not{}, L.Input{})
        case L.Reads{} Not{} L.Reads{}: a_young_cause_stays_young(more, Yet{}, L.Reads{})
        case L.Reads{} Not{} L.Writes{}: a_young_cause_stays_young(more, Not{}, L.Writes{})
        case L.Reads{} Yet{} L.Input{}: a_young_cause_stays_young(more, Yet{}, L.Input{})
        case L.Reads{} Yet{} L.Reads{}: a_young_cause_stays_young(more, Yet{}, L.Reads{})
        case L.Reads{} Yet{} L.Writes{}: a_young_cause_stays_young(more, Yet{}, L.Writes{})
        case L.Writes{} Not{} L.Input{}: a_young_cause_stays_young(more, Not{}, L.Input{})
        case L.Writes{} Not{} L.Reads{}: a_young_cause_stays_young(more, Not{}, L.Reads{})
        case L.Writes{} Not{} L.Writes{}: a_young_cause_stays_young(more, Yet{}, L.Writes{})
        case L.Writes{} Yet{} L.Input{}: a_young_cause_stays_young(more, Yet{}, L.Input{})
        case L.Writes{} Yet{} L.Reads{}: a_young_cause_stays_young(more, Yet{}, L.Reads{})
        case L.Writes{} Yet{} L.Writes{}: a_young_cause_stays_young(more, Yet{}, L.Writes{})
    case L.End{of} <> more:
      match of as cause:
        case L.Input{} Not{} L.Input{}: a_young_cause_stays_young(more, Not{}, L.Input{})
        case L.Input{} Not{} L.Reads{}: a_young_cause_stays_young(more, Not{}, L.Reads{})
        case L.Input{} Not{} L.Writes{}: a_young_cause_stays_young(more, Not{}, L.Writes{})
        case L.Input{} Yet{} L.Input{}: a_young_cause_stays_young(more, Not{}, L.Input{})
        case L.Input{} Yet{} L.Reads{}: a_young_cause_stays_young(more, Yet{}, L.Reads{})
        case L.Input{} Yet{} L.Writes{}: a_young_cause_stays_young(more, Yet{}, L.Writes{})
        case L.Reads{} Not{} L.Input{}: a_young_cause_stays_young(more, Not{}, L.Input{})
        case L.Reads{} Not{} L.Reads{}: a_young_cause_stays_young(more, Not{}, L.Reads{})
        case L.Reads{} Not{} L.Writes{}: a_young_cause_stays_young(more, Not{}, L.Writes{})
        case L.Reads{} Yet{} L.Input{}: a_young_cause_stays_young(more, Yet{}, L.Input{})
        case L.Reads{} Yet{} L.Reads{}: a_young_cause_stays_young(more, Not{}, L.Reads{})
        case L.Reads{} Yet{} L.Writes{}: a_young_cause_stays_young(more, Yet{}, L.Writes{})
        case L.Writes{} Not{} L.Input{}: a_young_cause_stays_young(more, Not{}, L.Input{})
        case L.Writes{} Not{} L.Reads{}: a_young_cause_stays_young(more, Not{}, L.Reads{})
        case L.Writes{} Not{} L.Writes{}: a_young_cause_stays_young(more, Not{}, L.Writes{})
        case L.Writes{} Yet{} L.Input{}: a_young_cause_stays_young(more, Yet{}, L.Input{})
        case L.Writes{} Yet{} L.Reads{}: a_young_cause_stays_young(more, Yet{}, L.Reads{})
        case L.Writes{} Yet{} L.Writes{}: a_young_cause_stays_young(more, Not{}, L.Writes{})
    case L.Read{} <> more:
      match as cause:
        case Not{} L.Input{}: a_young_cause_stays_young(more, Not{}, L.Input{})
        case Not{} L.Reads{}: a_young_cause_stays_young(more, Not{}, L.Reads{})
        case Not{} L.Writes{}: a_young_cause_stays_young(more, Not{}, L.Writes{})
        case Yet{} L.Input{}: a_young_cause_stays_young(more, Not{}, L.Input{})
        case Yet{} L.Reads{}: a_young_cause_stays_young(more, Not{}, L.Reads{})
        case Yet{} L.Writes{}: a_young_cause_stays_young(more, Yet{}, L.Writes{})
    case L.Restart{} <> more:
      match as cause:
        case Not{} L.Input{}: a_young_cause_stays_young(more, Not{}, L.Input{})
        case Not{} L.Reads{}: a_young_cause_stays_young(more, Not{}, L.Reads{})
        case Not{} L.Writes{}: a_young_cause_stays_young(more, Not{}, L.Writes{})
        case Yet{} L.Input{}: a_young_cause_stays_young(more, Yet{}, L.Input{})
        case Yet{} L.Reads{}: a_young_cause_stays_young(more, Yet{}, L.Reads{})
        case Yet{} L.Writes{}: a_young_cause_stays_young(more, Yet{}, L.Writes{})
    case L.Stop{} <> more:
      match as cause:
        case Not{} L.Input{}: a_young_cause_stays_young(more, Not{}, L.Input{})
        case Not{} L.Reads{}: a_young_cause_stays_young(more, Not{}, L.Reads{})
        case Not{} L.Writes{}: a_young_cause_stays_young(more, Not{}, L.Writes{})
        case Yet{} L.Input{}: a_young_cause_stays_young(more, Not{}, L.Input{})
        case Yet{} L.Reads{}: a_young_cause_stays_young(more, Not{}, L.Reads{})
        case Yet{} L.Writes{}: a_young_cause_stays_young(more, Not{}, L.Writes{})

def L.no_wait_runs_out_within_a_patience(events, cause):
  a_young_cause_stays_young(events, Not{}, cause)

def L.an_end_leaves_no_wait_due(wait):
  match wait:
    case L.Waits{L.Clear{}, L.Clear{}, L.Clear{}}: {==}
    case L.Waits{L.Clear{}, L.Clear{}, L.Since{}}: {==}
    case L.Waits{L.Clear{}, L.Clear{}, L.Through{}}: {==}
    case L.Waits{L.Clear{}, L.Since{}, L.Clear{}}: {==}
    case L.Waits{L.Clear{}, L.Since{}, L.Since{}}: {==}
    case L.Waits{L.Clear{}, L.Since{}, L.Through{}}: {==}
    case L.Waits{L.Clear{}, L.Through{}, L.Clear{}}: {==}
    case L.Waits{L.Clear{}, L.Through{}, L.Since{}}: {==}
    case L.Waits{L.Clear{}, L.Through{}, L.Through{}}: {==}
    case L.Waits{L.Since{}, L.Clear{}, L.Clear{}}: {==}
    case L.Waits{L.Since{}, L.Clear{}, L.Since{}}: {==}
    case L.Waits{L.Since{}, L.Clear{}, L.Through{}}: {==}
    case L.Waits{L.Since{}, L.Since{}, L.Clear{}}: {==}
    case L.Waits{L.Since{}, L.Since{}, L.Since{}}: {==}
    case L.Waits{L.Since{}, L.Since{}, L.Through{}}: {==}
    case L.Waits{L.Since{}, L.Through{}, L.Clear{}}: {==}
    case L.Waits{L.Since{}, L.Through{}, L.Since{}}: {==}
    case L.Waits{L.Since{}, L.Through{}, L.Through{}}: {==}
    case L.Waits{L.Through{}, L.Clear{}, L.Clear{}}: {==}
    case L.Waits{L.Through{}, L.Clear{}, L.Since{}}: {==}
    case L.Waits{L.Through{}, L.Clear{}, L.Through{}}: {==}
    case L.Waits{L.Through{}, L.Since{}, L.Clear{}}: {==}
    case L.Waits{L.Through{}, L.Since{}, L.Since{}}: {==}
    case L.Waits{L.Through{}, L.Since{}, L.Through{}}: {==}
    case L.Waits{L.Through{}, L.Through{}, L.Clear{}}: {==}
    case L.Waits{L.Through{}, L.Through{}, L.Since{}}: {==}
    case L.Waits{L.Through{}, L.Through{}, L.Through{}}: {==}

def L.a_stop_leaves_no_wait(wait):
  match wait:
    case L.Waits{_, _, _}: {==}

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
