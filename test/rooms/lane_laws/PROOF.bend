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
