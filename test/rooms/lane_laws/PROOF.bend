import Base
import ./LAWS.bend as L

def L.a_started_lane_blocks_until_release_and_preserves_the_next_turn(turn, rest): {==}

def L.resumed_delivery_blocks_without_taking_a_waiting_turn(waiting): {==}

def L.holding_triggers_in_batches_preserves_the_same_unheld_suffix(triggers, first, second):
  match triggers first second:
    case Nil{} 0n 0n: {==}
    case Nil{} 0n 1n+b: {==}
    case Nil{} 1n+a _: {==}
    case trigger <> rest 0n 0n: {==}
    case trigger <> rest 0n 1n+b: {==}
    case trigger <> rest 1n+a b:
      L.holding_triggers_in_batches_preserves_the_same_unheld_suffix(rest, a, b)

def L.holding_zero_keeps_the_queue(triggers):
  match triggers:
    case Nil{}: {==}
    case _ <> _: {==}

def L.holding_one_consumes_the_first_trigger(trigger, rest):
  L.holding_zero_keeps_the_queue(rest)

def L.dispatch_cannot_take_another_turn_from_a_busy_lane(waiting,history):
  match history:
    case Nil{}: {==}
    case _ <> rest: L.dispatch_cannot_take_another_turn_from_a_busy_lane(waiting,rest)

def L.only_settlements_advance_the_queue_across_any_retry_history(waiting,history):
  match waiting history:
    case _ Nil{}:
      Equal.cong(List<&2,Nat>,L.Lane,xs => L.Idle{xs},waiting,L.hold(waiting,0n),
        Equal.sym(List<&2,Nat>,L.hold(waiting,0n),waiting,L.holding_zero_keeps_the_queue(waiting)))
    case Nil{} L.Park{} <> rest: L.only_settlements_advance_the_queue_across_any_retry_history([],rest)
    case Nil{} L.Settle{} <> rest: L.only_settlements_advance_the_queue_across_any_retry_history([],rest)
    case head <> tail L.Park{} <> rest:
      L.only_settlements_advance_the_queue_across_any_retry_history(head <> tail,rest)
    case _ <> tail L.Settle{} <> rest:
      L.only_settlements_advance_the_queue_across_any_retry_history(tail,rest)
