import Base

# At a reading the binding replaces any old alarm. Positive delays
# schedule a wake, zero asks for a drain and a negative answer disarms.
# A drain already in progress or parked on failure owns its continuation.
# The law bounds the requested wake. A runtime can dispatch a timer late.
type Reading is Data:
  Idle{}
  Drain{}
  DelayMs{delay: Nat}

type Action is Data:
  Rest{}
  Kick{}
  Wake{after: Nat}

def schedule(+reading: Reading, busy: Bool, elapsed: Nat, cap: Nat) -> Action:
  match reading:
    case Idle{}: Rest{}
    case Drain{}:
      match busy:
        case True{}: Rest{}
        case False{}: Kick{}
    case DelayMs{delay}: Wake{Nat.min(cap, Nat.sub(delay, elapsed))}

# Elapsed is the time spent since the sample. A timer with a smaller
# range wakes early and reads again. Late registration asks for zero.
def by(+action: Action, remaining: Nat) -> Bool:
  match action:
    case Wake{delay}: Nat.is_le(delay, remaining)
    case _: False{}

# Follow one outstanding timer across a new reading. A callback can
# ask for a reading only if it still owns the alarm. A retained timer
# with the same deadline represents the current callback.
type Alarm is Data:
  Off{}
  Armed{current: Bool, after: Nat}

def replace(+alarm: Alarm, +action: Action) -> Alarm:
  match alarm action:
    case _ Wake{after}: Armed{True{}, after}
    case _ _: Off{}

def fire(+alarm: Alarm, +current: Bool) -> Bool:
  match alarm current:
    case Armed{active, _} True{}: active
    case Armed{active, _} False{}: Bool.not(active)
    case _ _: False{}

law an_idle_host_cancels_its_alarm:
  for +after: Nat
  for +busy: Bool
  for +elapsed: Nat
  for +cap: Nat
  for +current: Bool
  {fire(replace(Armed{False{}, after}, schedule(Idle{}, busy, elapsed, cap)), current) == False{} : Bool}

law only_the_replacement_can_read_the_clock:
  for +after: Nat
  for +delay: Nat
  for +current: Bool
  {fire(replace(Armed{False{}, after}, Wake{delay}), current) == current : Bool}

law the_next_wake_fits_the_returned_delay:
  for +delay: Nat
  for +elapsed: Nat
  for +cap: Nat
  for +busy: Bool
  {by(schedule(DelayMs{1n+delay}, busy, elapsed, 1n+cap), Nat.sub(1n+delay, elapsed)) == True{} : Bool}

law a_due_drain_has_one_owner:
  for +busy: Bool
  for +elapsed: Nat
  for +cap: Nat
  {Nat.add(owned(busy), kicks(schedule(Drain{}, busy, elapsed, cap))) == 1n : Nat}

def owned(+busy: Bool) -> Nat:
  match busy:
    case True{}: 1n
    case False{}: 0n

def kicks(+action: Action) -> Nat:
  match action:
    case Kick{}: 1n
    case _: 0n

law a_positive_delay_sleeps_while_time_remains:
  for +delay: Nat
  for +cap: Nat
  for +busy: Bool
  {schedule(DelayMs{1n+delay}, busy, 0n, 1n+cap) == Wake{1n+Nat.min(cap, delay)} : Action}

# A failed drain owns one continuation until its retry. A due memory
# reading can overlap any number of other drains during that delay.
type DrainState is Data:
  Free{}
  Parked{}
  Running{}

def busy(+state: DrainState) -> Bool:
  match state:
    case Free{}: False{}
    case _: True{}

def claim(+action: Action, state: DrainState) -> DrainState:
  match action:
    case Kick{}: Running{}
    case _: state

def overlap(n: Nat, +state: DrainState) -> DrainState:
  match n:
    case 0n: state
    case 1n+m: overlap(m, claim(schedule(Drain{}, busy(state), 0n, 1n), state))

def retry(+state: DrainState) -> DrainState:
  match state:
    case Parked{}: Running{}
    case _: state

law competing_drains_cannot_spend_the_retry_delay:
  for +n: Nat
  {overlap(n, Parked{}) == Parked{} : DrainState}

law the_retry_releases_a_parked_drain:
  for +n: Nat
  {retry(overlap(n, Parked{})) == Running{} : DrainState}

law an_idle_drain_runs_on_demand:
  for +n: Nat
  {overlap(1n+n, Free{}) == Running{} : DrainState}
