import Base

# One call to invocation/session.rs acquire. At each check the caller
# can observe host shutdown, durable Stop, remaining deadline budget and
# the shared provider lease. A free lease includes the check immediately
# after unlock. Zero budget includes equality with the deadline.
type Check is Data:
  Seen{shutdown: Bool, called_off: Bool, left: Nat, free: Bool}

type Admission is Data:
  Checking{waited: Bool}
  NotStarted{}
  CalledOff{}
  Expired{waited: Bool}
  Granted{}

def check(waited: Bool, facts: Check) -> Admission:
  match facts:
    case Seen{True{}, _, _, _}: NotStarted{}
    case Seen{False{}, True{}, _, _}: CalledOff{}
    case Seen{False{}, False{}, 0n, _}: Expired{waited}
    case Seen{False{}, False{}, 1n+_, False{}}: Checking{True{}}
    case Seen{False{}, False{}, 1n+_, True{}}: Granted{}

def observe(state: Admission, facts: Check) -> Admission:
  match state:
    case Checking{waited}: check(waited,facts)
    case NotStarted{}: NotStarted{}
    case CalledOff{}: CalledOff{}
    case Expired{waited}: Expired{waited}
    case Granted{}: Granted{}

def decide(history: List<&2, Check>, +state: Admission) -> Admission:
  match history:
    case Nil{}: state
    case facts <> rest: decide(rest,observe(state,facts))

# A finite prefix in which the waiter remains eligible, but no lease is
# available. At each check the remaining budget is strictly positive.
def busy(budgets: List<&2, Nat>, +tail: List<&2, Check>) -> List<&2, Check>:
  match budgets:
    case Nil{}: tail
    case left <> rest: Seen{False{},False{},1n+left,False{}} <> busy(rest,tail)

law busy_checks_preserve_the_next_decision_and_record_the_wait:
  for +budgets: List<&2, Nat>
  for +waited: Bool
  for +left: Nat
  for +tail: List<&2, Check>
  {decide(busy(left <> budgets,tail),Checking{waited}) == decide(tail,Checking{True{}}) : Admission}

law host_shutdown_wins_over_every_other_observation:
  for +waited: Bool
  for +called_off: Bool
  for +left: Nat
  for +free: Bool
  for +tail: List<&2, Check>
  {decide(Seen{True{},called_off,left,free} <> tail,Checking{waited}) == NotStarted{} : Admission}

law a_durable_stop_wins_even_at_unlock_or_expiry:
  for +waited: Bool
  for +left: Nat
  for +free: Bool
  for +tail: List<&2, Check>
  {decide(Seen{False{},True{},left,free} <> tail,Checking{waited}) == CalledOff{} : Admission}

law expiry_preserves_whether_the_provider_was_busy:
  for +waited: Bool
  for +free: Bool
  for +tail: List<&2, Check>
  {decide(Seen{False{},False{},0n,free} <> tail,Checking{waited}) == Expired{waited} : Admission}

law an_eligible_turn_takes_the_lease_when_available:
  for +waited: Bool
  for +left: Nat
  for +tail: List<&2, Check>
  {decide(Seen{False{},False{},1n+left,True{}} <> tail,Checking{waited}) == Granted{} : Admission}
