import Base

# IDs abstract away from the ledger's storage and cursor representation.
type Lane is Data:
  Idle{waiting: List<&2, Nat>}
  Busy{waiting: List<&2, Nat>}

type Next is Data:
  NoTurn{}
  Runnable{turn: Nat}

def front(turns: List<&2, Nat>) -> Next:
  match turns:
    case Nil{}: NoTurn{}
    case turn <> _: Runnable{turn}

def eligible(lane: Lane) -> Next:
  match lane:
    case Idle{waiting}: front(waiting)
    case Busy{_}: NoTurn{}

# Only a nonempty idle lane may start a turn.
def started(turn: Nat, rest: List<&2, Nat>) -> Lane:
  Busy{rest}

def resume_delivery(lane: Lane) -> Lane:
  match lane:
    case Idle{waiting}: Busy{waiting}
    case Busy{waiting}: Busy{waiting}

def release(lane: Lane) -> Lane:
  match lane:
    case Idle{waiting}: Idle{waiting}
    case Busy{waiting}: Idle{waiting}

def hold(triggers: List<&2, Nat>, count: Nat) -> List<&2, Nat>:
  match triggers count:
    case Nil{} _: Nil{}
    case trigger <> rest 0n: trigger <> rest
    case _ <> rest 1n+k: hold(rest, k)

law a_started_lane_blocks_until_release_and_preserves_the_next_turn:
  for +turn: Nat
  for +rest: List<&2, Nat>
  {[eligible(Idle{turn <> rest}), eligible(started(turn, rest)),
    eligible(release(started(turn, rest)))] ==
    [Runnable{turn}, NoTurn{}, front(rest)] : List<&2, Next>}

law resumed_delivery_blocks_without_taking_a_waiting_turn:
  for +waiting: List<&2, Nat>
  {[eligible(resume_delivery(Idle{waiting})), eligible(release(resume_delivery(Idle{waiting})))] ==
    [NoTurn{}, front(waiting)] : List<&2, Next>}

law holding_triggers_in_batches_preserves_the_same_unheld_suffix:
  for +triggers: List<&2, Nat>
  for +first: Nat
  for +second: Nat
  {hold(hold(triggers, first), second) == hold(triggers, Nat.add(first, second)) : List<&2, Nat>}

law holding_zero_keeps_the_queue:
  for +triggers: List<&2, Nat>
  {hold(triggers, 0n) == triggers : List<&2, Nat>}

law holding_one_consumes_the_first_trigger:
  for +trigger: Nat
  for +rest: List<&2, Nat>
  {hold(trigger <> rest, 1n) == rest : List<&2, Nat>}
