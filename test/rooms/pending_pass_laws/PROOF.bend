import Base
import ./LAWS.bend as L

def L.only_the_latest_pass_can_fire(previous, first, latest):
  {==}

def L.a_cancelled_pass_cannot_fire(previous):
  {==}

def L.firing_twice_runs_at_most_once(previous):
  match previous:
    case L.Empty{}: {==}
    case L.Held{id}: {==}
