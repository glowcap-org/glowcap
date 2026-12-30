import Base
import ./LAWS.bend as L
import ./HOLDER_PROOF.bend as Holder

def L.a_refused_smallest_step_waits_for_a_commit(refused, running, pressed, orphan, grown): {==}

def L.a_failed_step_waits_for_the_store_to_move(running, pressed, orphan, grown): {==}

def L.a_commit_ends_every_wait(wait, refused, pressed, orphan, grown):
  match wait:
    case L.Nothing{}: {==}
    case L.Commit{}: {==}
    case L.Write{}: {==}

def L.a_full_store_in_use_does_not_trace_again(wait, committed, refused, pressed):
  match wait:
    case L.Nothing{}:
      match pressed:
        case True{}: {==}
        case False{}: {==}
    case L.Commit{}:
      match committed:
        case True{}:
          match pressed:
            case True{}: {==}
            case False{}: {==}
        case False{}: {==}
    case L.Write{}:
      match committed:
        case True{}:
          match pressed:
            case True{}: {==}
            case False{}: {==}
        case False{}:
          match refused:
            case True{}:
              match pressed:
                case True{}: {==}
                case False{}: {==}
            case False{}: {==}

def L.pressure_with_a_possible_orphan_is_due(committed, refused, running, grown):
  match running:
    case True{}: {==}
    case False{}: {==}

def L.growth_is_due(committed, refused, running, pressed, orphan):
  match running:
    case True{}: {==}
    case False{}:
      match pressed:
        case True{}:
          match orphan:
            case True{}: {==}
            case False{}: {==}
        case False{}: {==}

def L.the_smallest_step_waits_for_a_commit(odd): {==}

def L.a_larger_step_is_halved_and_tried_at_once(rest, odd): {==}

law zero_is_a_lower_bound:
  for +n: Nat
  {Nat.is_le(0n, n) == True{} : Bool}

def zero_is_a_lower_bound(n):
  match n:
    case 0n: {==}
    case 1n+rest: {==}

law a_number_is_below_itself_and_more:
  for +n: Nat
  for +more: Nat
  {Nat.is_le(1n+n, Nat.add(n, 1n+more)) == True{} : Bool}

def a_number_is_below_itself_and_more(n, more):
  match n:
    case 0n: zero_is_a_lower_bound(more)
    case 1n+rest: a_number_is_below_itself_and_more(rest, more)

def L.a_halved_step_is_smaller(rest, odd):
  a_number_is_below_itself_and_more(rest, Nat.add(rest, L.bit(odd)))
