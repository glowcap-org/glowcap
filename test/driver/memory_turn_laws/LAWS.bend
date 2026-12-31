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

# A slot can have several reasons to stay under observation. Waiting
# includes a retry in either direction. A drained output prefix or a
# completed retry can still leave an empty receive buffer to recover.
type Slot is Data:
  Slot{session: Nat, waiting: Bool, output: Bool, buffer: Bool}

type Work is Data:
  VisitWait{}
  VisitOutput{}
  VisitBuffer{}

def observed(+slots: List<&2, Slot>) -> List<&2, Slot>:
  match slots:
    case Nil{}: Nil{}
    case Slot{_, False{}, False{}, False{}} <> rest: observed(rest)
    case slot <> rest: slot <> observed(rest)

def visit(+work: Work, +slot: Slot, rest: List<&2, Nat>) -> List<&2, Nat>:
  match work slot:
    case VisitWait{} Slot{id, True{}, _, _}: id <> rest
    case VisitOutput{} Slot{id, _, True{}, _}: id <> rest
    case VisitBuffer{} Slot{id, _, _, True{}}: id <> rest
    case _ _: rest

def sessions(+work: Work, +slots: List<&2, Slot>) -> List<&2, Nat>:
  match slots:
    case Nil{}: Nil{}
    case slot <> rest: visit(work, slot, sessions(work, rest))

# For each job compare the exact session IDs in order, including an
# empty table. Ranking at close still needs all the live sessions.
law the_marked_walk_preserves_every_visit:
  for +slots: List<&2, Slot>
  for +work: Work
  {sessions(work, observed(slots)) == sessions(work, slots) : List<&2, Nat>}
