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

# One scheduler visit runs the oldest admitted turn until it either
# settles or is parked for another attempt (engine.rs ended / halted).
# Harness retries and outstanding delivery still hold the busy lane.
# A retry gets the same turn ID. No new arrivals in this projection.
type Outcome is Data:
  Park{}
  Settle{}

def halted(turn: Nat, lane: Lane) -> Lane:
  match lane:
    case Busy{waiting}: Idle{turn <> waiting}
    case Idle{waiting}: Idle{waiting}

def visit(+lane: Lane, outcome: Outcome) -> Lane:
  match lane:
    case Idle{turn <> rest}:
      match outcome:
        case Park{}: halted(turn,started(turn,rest))
        case Settle{}: release(started(turn,rest))
    case Idle{Nil{}}: Idle{Nil{}}
    case Busy{waiting}: Busy{waiting}

def schedule(history: List<&2, Outcome>, +lane: Lane) -> Lane:
  match history:
    case Nil{}: lane
    case outcome <> rest: schedule(rest,visit(lane,outcome))

def settlements(history: List<&2, Outcome>) -> Nat:
  match history:
    case Nil{}: 0n
    case Park{} <> rest: settlements(rest)
    case Settle{} <> rest: 1n+settlements(rest)

law dispatch_cannot_take_another_turn_from_a_busy_lane:
  for +waiting: List<&2, Nat>
  for +history: List<&2, Outcome>
  {schedule(history,Busy{waiting}) == Busy{waiting} : Lane}

law only_settlements_advance_the_queue_across_any_retry_history:
  for +waiting: List<&2, Nat>
  for +history: List<&2, Outcome>
  {schedule(history,Idle{waiting}) == Idle{hold(waiting,settlements(history))} : Lane}
