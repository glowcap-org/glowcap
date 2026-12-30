import Base

# Sessions that wait for memory are offered room in one pass over the
# marked sessions in row order. The pass starts at the turn: it offers the sessions from
# the turn on, then those before it. The next turn is the place after the
# session offered first.

def length(+sessions: List<&2, Nat>) -> Nat:
  match sessions:
    case Nil{}: 0n
    case session <> rest: 1n+length(rest)

def join(+before: List<&2, Nat>, after: List<&2, Nat>) -> List<&2, Nat>:
  match before:
    case Nil{}: after
    case session <> rest: session <> join(rest, after)

# The sessions a pass offers first: those from the turn on.
def from_turn(+turn: Nat, +sessions: List<&2, Nat>) -> List<&2, Nat>:
  match turn sessions:
    case 0n _: sessions
    case 1n+more Nil{}: Nil{}
    case 1n+more session <> rest: from_turn(more, rest)

# The sessions a pass offers last: those before the turn.
def before_turn(+turn: Nat, +sessions: List<&2, Nat>) -> List<&2, Nat>:
  match turn sessions:
    case 0n _: Nil{}
    case 1n+more Nil{}: Nil{}
    case 1n+more session <> rest: session <> before_turn(more, rest)

# A pass offers every session once: the two halves are the whole list,
# however it splits at the turn.
law a_pass_starts_at_the_turn:
  for +before: List<&2, Nat>
  for +after: List<&2, Nat>
  {from_turn(length(before), join(before, after)) == after : List<&2, Nat>}

law a_pass_ends_with_the_sessions_before_the_turn:
  for +before: List<&2, Nat>
  for +after: List<&2, Nat>
  {before_turn(length(before), join(before, after)) == before : List<&2, Nat>}

# The next turn is the place after the session offered first. That session
# is then the last one the next pass offers, so room that comes back does
# not go to the same session first twice while another waits.
law the_session_offered_first_is_offered_last_next:
  for +earlier: List<&2, Nat>
  for +first: Nat
  for +later: List<&2, Nat>
  {before_turn(1n+length(earlier), join(earlier, first <> later)) ==
   join(earlier, first <> Nil{}) : List<&2, Nat>}

law the_next_pass_starts_after_the_session_offered_first:
  for +earlier: List<&2, Nat>
  for +first: Nat
  for +later: List<&2, Nat>
  {from_turn(1n+length(earlier), join(earlier, first <> later)) == later : List<&2, Nat>}
