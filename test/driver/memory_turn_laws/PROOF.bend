import Base
import ./LAWS.bend as L

def L.a_pass_starts_at_the_turn(before, after):
  match before:
    case Nil{}:
      match after:
        case Nil{}: {==}
        case session <> rest: {==}
    case session <> rest: L.a_pass_starts_at_the_turn(rest, after)

def L.a_pass_ends_with_the_sessions_before_the_turn(before, after):
  match before:
    case Nil{}:
      match after:
        case Nil{}: {==}
        case session <> rest: {==}
    case session <> rest:
      Equal.cong(List<&2, Nat>, List<&2, Nat>, kept => session <> kept,
        L.before_turn(L.length(rest), L.join(rest, after)), rest,
        L.a_pass_ends_with_the_sessions_before_the_turn(rest, after))

def L.the_session_offered_first_is_offered_last_next(earlier, first, later):
  match earlier:
    case Nil{}:
      match later:
        case Nil{}: {==}
        case session <> rest: {==}
    case session <> rest:
      Equal.cong(List<&2, Nat>, List<&2, Nat>, kept => session <> kept,
        L.before_turn(1n+L.length(rest), L.join(rest, first <> later)), L.join(rest, first <> Nil{}),
        L.the_session_offered_first_is_offered_last_next(rest, first, later))

def L.the_next_pass_starts_after_the_session_offered_first(earlier, first, later):
  match earlier:
    case Nil{}:
      match later:
        case Nil{}: {==}
        case session <> rest: {==}
    case session <> rest: L.the_next_pass_starts_after_the_session_offered_first(rest, first, later)
