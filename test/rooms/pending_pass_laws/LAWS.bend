import Base

# A pending pass holds an opaque callback identity. A scheduler fires each
# live callback once and obeys cancellation. Time and layout stay outside.
type Pass is Data:
  Empty{}
  Held{id: Nat}

def start(previous: Pass, id: Nat) -> Pass:
  Held{id}

def cancel(previous: Pass) -> Pass:
  Empty{}

type Fired is Data:
  Result{delivered: Pass, pending: Pass}

def fire(pass: Pass) -> Fired:
  match pass:
    case Empty{}: Result{Empty{}, Empty{}}
    case Held{id}: Result{Held{id}, Empty{}}

def pending_after(event: Fired) -> Pass:
  match event:
    case Result{_, pending}: pending

law only_the_latest_pass_can_fire:
  for +previous: Pass
  for +first: Nat
  for +latest: Nat
  {fire(start(start(previous, first), latest)) ==
    Result{Held{latest}, Empty{}} : Fired}

law a_cancelled_pass_cannot_fire:
  for +previous: Pass
  {fire(cancel(previous)) == Result{Empty{}, Empty{}} : Fired}

law firing_twice_runs_at_most_once:
  for +previous: Pass
  {fire(pending_after(fire(previous))) == Result{Empty{}, Empty{}} : Fired}
