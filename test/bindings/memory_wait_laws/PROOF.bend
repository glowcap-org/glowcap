import Base
import ./LAWS.bend as L
import ../../../bindings/proofs/memory_wait/WRITER.bend as Writer

def L.an_idle_host_cancels_its_alarm(after, busy, elapsed, cap, current):
  match current:
    case True{}: {==}
    case False{}: {==}

def L.only_the_replacement_can_read_the_clock(after, delay, current):
  match current:
    case True{}: {==}
    case False{}: {==}

def no_later(cap: Nat, +remaining: Nat) ->
    {Nat.is_le(Nat.min(cap, remaining), remaining) == True{} : Bool}:
  match cap remaining:
    case 0n 0n: {==}
    case 0n 1n+_: {==}
    case 1n+_ 0n: {==}
    case 1n+c 1n+r: no_later(c, r)

def L.the_next_wake_fits_the_returned_delay(delay, elapsed, cap, busy):
  no_later(1n+cap, Nat.sub(1n+delay, elapsed))

def L.a_due_drain_has_one_owner(busy, elapsed, cap):
  match busy:
    case True{}: {==}
    case False{}: {==}

def L.a_positive_delay_sleeps_while_time_remains(delay, cap, busy): {==}

def L.competing_drains_cannot_spend_the_retry_delay(n):
  match n:
    case 0n: {==}
    case 1n+m: L.competing_drains_cannot_spend_the_retry_delay(m)

def L.the_retry_releases_a_parked_drain(n):
  match n:
    case 0n: {==}
    case 1n+m: L.the_retry_releases_a_parked_drain(m)

def L.an_idle_drain_runs_on_demand(n):
  match n:
    case 0n: {==}
    case 1n+m: L.an_idle_drain_runs_on_demand(m)
