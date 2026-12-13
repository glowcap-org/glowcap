import Base

# Follow one issued challenge across dismissed journal rows. Classification
# below takes the host’s verification result as input. Restart, expiry and
# replacement invalidate the challenge. The command itself is opaque.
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

# At the consume boundary, opening and code are independent identities.
# "verified" means the host accepted both session snapshots. The monotonic
# remaining lifetime saturates at zero. A new code must differ from its
# predecessor for the old response to count as a wrong code.
def compare(same_opening: Bool, same_code: Bool) -> ChallengeEvent:
  match same_opening same_code:
    case False{} _: Attempt{OtherOpening{}}
    case True{} False{}: Attempt{WrongCode{}}
    case True{} True{}: Confirm{}

def classify(verified: Bool, left: Nat, opening: Nat, code: Nat, source: Nat, supplied: Nat) -> ChallengeEvent:
  match verified left:
    case False{} _: Attempt{Unverified{}}
    case True{} 0n: Invalidate{}
    case True{} 1n+_: compare(Nat.is_eq(opening,source),Nat.is_eq(code,supplied))

law unverified_evidence_never_reaches_the_challenge:
  for left: Nat
  for opening: Nat
  for code: Nat
  for source: Nat
  for supplied: Nat
  {classify(False{},left,opening,code,source,supplied) == Attempt{Unverified{}} : ChallengeEvent}

law expiry_wins_even_when_the_code_is_correct:
  for opening: Nat
  for code: Nat
  for source: Nat
  for supplied: Nat
  {classify(True{},0n,opening,code,source,supplied) == Invalidate{} : ChallengeEvent}

law any_other_opening_is_unrelated:
  for +left: Nat
  for +opening: Nat
  for +code: Nat
  for +source: Nat
  for +supplied: Nat
  for distinct: {Nat.is_eq(opening,source) == False{} : Bool}
  {classify(True{},1n+left,opening,code,source,supplied) == Attempt{OtherOpening{}} : ChallengeEvent}

law an_old_code_does_not_consume_its_replacement:
  for +left: Nat
  for +opening: Nat
  for +code: Nat
  for +old: Nat
  for distinct: {Nat.is_eq(code,old) == False{} : Bool}
  {classify(True{},1n+left,opening,code,opening,old) == Attempt{WrongCode{}} : ChallengeEvent}

law a_correct_response_confirms_while_time_remains:
  for +left: Nat
  for +opening: Nat
  for +code: Nat
  {classify(True{},1n+left,opening,code,opening,code) == Confirm{} : ChallengeEvent}

# Stop, remove and restart require two observations, one on entry and
# one immediately before down. These checks do not lock the remote bot.
# A missing container differs from a container with no readable report.
type Snapshot is Data:
  Absent{}
  Unreadable{}
  Report{running: Bool, open: Nat, sending: Nat, queued: Nat}

type Health is Data:
  Stopped{}
  Unavailable{}
  Idle{}
  Busy{}

def health(report: Snapshot) -> Health:
  match report:
    case Absent{}: Stopped{}
    case Unreadable{}: Unavailable{}
    case Report{False{},_,_,_}: Unavailable{}
    case Report{True{},0n,0n,0n}: Idle{}
    case Report{True{},_,_,_}: Busy{}

def permits(status: Health) -> Bool:
  match status:
    case Stopped{}: True{}
    case Idle{}: True{}
    case _: False{}

def take_down(first: Snapshot, last: Snapshot) -> Bool:
  Bool.and(permits(health(first)),permits(health(last)))

# Count evidence of work independently. The counters can overlap.
# Only zero matters, and mathematical addition cannot overflow.
def quiet(report: Snapshot) -> Bool:
  match report:
    case Absent{}: True{}
    case Report{True{},open,sending,queued}: Nat.is_eq(Nat.add(open,Nat.add(sending,queued)),0n)
    case _: False{}

law both_observations_must_establish_no_work:
  for +first: Snapshot
  for +last: Snapshot
  {take_down(first,last) == Bool.and(quiet(first),quiet(last)) : Bool}
