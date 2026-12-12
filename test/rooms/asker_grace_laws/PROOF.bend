import Base
import ./LAWS.bend as L

def L.hard_wait_dominates_grace(grace, fresh): {==}

def L.before_grace_no_confirmation_shortens(hard, left, stamp, fresh): {==}

def L.without_absence_only_hard_wait_declines(hard, fresh): {==}

def L.matching_fresh_absence_shortens(hard, stamp):
  match stamp:
    case 0n: {==}
    case 1n+rest: L.matching_fresh_absence_shortens(hard, rest)

def L.online_confirmation_keeps_waiting(hard, stamp): {==}

def L.unknown_confirmation_keeps_waiting(hard, stamp): {==}

def L.later_absence_is_not_the_confirmed_absence(hard, stamp, gap):
  match stamp:
    case 0n: {==}
    case 1n+rest: L.later_absence_is_not_the_confirmed_absence(hard, rest, gap)

def L.earlier_absence_is_not_the_confirmed_absence(hard, stamp, gap):
  match stamp:
    case 0n: {==}
    case 1n+rest: L.earlier_absence_is_not_the_confirmed_absence(hard, rest, gap)

def L.terminal_schedules_never_decline_again(schedule):
  match schedule:
    case Nil{}: {==}
    case fresh <> rest: {==}

def L.hard_expiry_declines_once_for_any_suffix(schedule, grace, fresh):
  {==}

def L.unacknowledged_decline_cannot_skip_the_head(head, suffix): {==}

def L.settled_head_exposes_the_entire_suffix(head, next, suffix): {==}
