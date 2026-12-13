import Base

# Pinned CapTP draft, "Ending a session" and "op:abort".
# A session and one of its caller-visible promises. Quantifying over the
# promise covers any observer of that session. Values and causes are opaque.
# ObserveAbort starts at a decoded partner abort. Transport retirement,
# cleanup of session tables, and propagation to actual callers need witnesses.
type Outcome is Data:
  Fulfilled{value: Nat}
  Broken{cause: Nat}

type Promise is Data:
  Pending{}
  Settled{outcome: Outcome}

type Session is Data:
  Active{promise: Promise}
  Closed{outcome: Outcome}

type Observation is Data:
  ObserveAbort{cause: Nat}
  Settle{outcome: Outcome}

def session_allows_delivery(session: Session) -> Bool:
  match session:
    case Active{_}: True{}
    case Closed{_}: False{}

def observe(+session: Session, event: Observation) -> Session:
  match session event:
    case Active{Pending{}} ObserveAbort{cause}: Closed{Broken{cause}}
    case Active{Settled{outcome}} ObserveAbort{_}: Closed{outcome}
    case Active{Pending{}} Settle{outcome}: Active{Settled{outcome}}
    case other _: other

def run(+events: List<&2, Observation>, session: Session) -> Session:
  match events:
    case Nil{}: session
    case event <> rest: run(rest, observe(session, event))

law abort_breaks_pending_with_its_cause:
  for +cause: Nat
  {observe(Active{Pending{}}, ObserveAbort{cause}) == Closed{Broken{cause}} : Session}

law abort_preserves_a_result_already_observed:
  for +cause: Nat
  for +outcome: Outcome
  {observe(Active{Settled{outcome}}, ObserveAbort{cause}) == Closed{outcome} : Session}

law closed_is_terminal:
  for +events: List<&2, Observation>
  for +outcome: Outcome
  {run(events, Closed{outcome}) == Closed{outcome} : Session}

law no_delivery_after_abort:
  for +events: List<&2, Observation>
  for +cause: Nat
  for +promise: Promise
  {session_allows_delivery(run(ObserveAbort{cause} <> events, Active{promise})) == False{} : Bool}

law open_admits_delivery:
  for +promise: Promise
  {session_allows_delivery(Active{promise}) == True{} : Bool}
