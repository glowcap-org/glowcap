import Base
import ./LAWS.bend as L

def L.an_empty_slot_cannot_authorize_any_history(events):
  match events:
    case Nil{}: {==}
    case L.Attempt{_} <> rest: L.an_empty_slot_cannot_authorize_any_history(rest)
    case L.Confirm{} <> rest: L.an_empty_slot_cannot_authorize_any_history(rest)
    case L.Invalidate{} <> rest: L.an_empty_slot_cannot_authorize_any_history(rest)

def L.unrelated_attempts_cannot_steal_or_consume_a_confirmation(noise,tail,state):
  match noise:
    case Nil{}: {==}
    case _ <> rest: L.unrelated_attempts_cannot_steal_or_consume_a_confirmation(rest,tail,state)

def L.a_live_confirmation_releases_exactly_its_command_once(command,noise,tail):
  match noise:
    case Nil{}:
      Equal.cong(List<&2, Nat>,List<&2, Nat>,xs => command <> xs,
        L.run(tail,L.Empty{}),Nil{},L.an_empty_slot_cannot_authorize_any_history(tail))
    case _ <> rest: L.a_live_confirmation_releases_exactly_its_command_once(command,rest,tail)

def L.invalidation_prevents_every_later_replay(command,noise,tail):
  match noise:
    case Nil{}: L.an_empty_slot_cannot_authorize_any_history(tail)
    case _ <> rest: L.invalidation_prevents_every_later_replay(command,rest,tail)
