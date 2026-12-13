import Base

# Follow one issued challenge, after authenticating the DM and dismissing
# its journal row. The command is opaque. A fresh challenge supersedes
# this one. Restart, expiry and replacement all invalidate the old code.
type Unrelated is Data:
  OtherOpening{}
  WrongCode{}
  Unverified{}

type ChallengeEvent is Data:
  Attempt{reason: Unrelated}
  Invalidate{}
  Confirm{}

type Pending is Data:
  Waiting{command: Nat}
  Empty{}

def remaining(+event: ChallengeEvent, state: Pending) -> Pending:
  match event:
    case Attempt{_}: state
    case _: Empty{}

def execute(+event: ChallengeEvent, +state: Pending, later: List<&2, Nat>) -> List<&2, Nat>:
  match event state:
    case Confirm{} Waiting{command}: command <> later
    case _ _: later

def run(history: List<&2, ChallengeEvent>, +state: Pending) -> List<&2, Nat>:
  match history:
    case Nil{}: Nil{}
    case +event <> rest: execute(event,state,run(rest,remaining(event,state)))

def insert(noise: List<&2, Unrelated>, +tail: List<&2, ChallengeEvent>) -> List<&2, ChallengeEvent>:
  match noise:
    case Nil{}: tail
    case reason <> rest: Attempt{reason} <> insert(rest,tail)

law an_empty_slot_cannot_authorize_any_history:
  for +events: List<&2, ChallengeEvent>
  {run(events,Empty{}) == Nil{} : List<&2, Nat>}

law unrelated_attempts_cannot_steal_or_consume_a_confirmation:
  for +noise: List<&2, Unrelated>
  for +tail: List<&2, ChallengeEvent>
  for +state: Pending
  {run(insert(noise,tail),state) == run(tail,state) : List<&2, Nat>}

law a_live_confirmation_releases_exactly_its_command_once:
  for +command: Nat
  for +noise: List<&2, Unrelated>
  for +tail: List<&2, ChallengeEvent>
  {run(insert(noise,Confirm{} <> tail),Waiting{command}) == [command] : List<&2, Nat>}

law invalidation_prevents_every_later_replay:
  for +command: Nat
  for +noise: List<&2, Unrelated>
  for +tail: List<&2, ChallengeEvent>
  {run(insert(noise,Invalidate{} <> tail),Waiting{command}) == Nil{} : List<&2, Nat>}
