import Base
import ./INPUT.bend as I

def I.refused_opens_leave_the_registry_untouched(n, id, sessions):
  match n:
    case 0n: {==}
    case 1n+m: I.refused_opens_leave_the_registry_untouched(m, id, sessions)

def I.reopening_after_relief_registers_once(n, id, sessions):
  match n:
    case 0n: {==}
    case 1n+m: I.reopening_after_relief_registers_once(m, id, sessions)

def I.a_floor_allows_a_call_only_when_it_fits(floor, fits):
  match floor fits:
    case True{} True{}: {==}
    case True{} False{}: {==}
    case False{} True{}: {==}
    case False{} False{}: {==}

def I.a_release_never_queues_behind_the_soft_limit(floor, fits): {==}

def I.refused_records_stay_whole_and_in_order(n, front, tail):
  match n:
    case 0n: {==}
    case 1n+m: I.refused_records_stay_whole_and_in_order(m, front, tail)

def I.the_first_success_consumes_only_the_front(n, front, tail, floor, fits):
  match n:
    case 0n: {==}
    case 1n+m: I.the_first_success_consumes_only_the_front(m, front, tail, floor, fits)

def I.an_accepted_call_never_waits_for_a_floor(front, tail, floor): {==}

def I.failure_after_acceptance_leaves_no_retry(front, tail, floor, later):
  match later:
    case Nil{}: {==}
    case _ <> rest: I.failure_after_acceptance_leaves_no_retry(front, tail, floor, rest)

def I.memory_retries_preserve_the_close_deadline(n, deadline):
  match n:
    case 0n: {==}
    case 1n+m: I.memory_retries_preserve_the_close_deadline(m, deadline)

def I.a_still_blocked_wire_times_out(n, deadline):
  match n:
    case 0n: {==}
    case 1n+m: I.a_still_blocked_wire_times_out(m, deadline)

def I.relief_before_the_deadline_closes_cleanly(n, deadline):
  match n:
    case 0n: {==}
    case 1n+m: I.relief_before_the_deadline_closes_cleanly(m, deadline)
