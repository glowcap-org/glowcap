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

def L.unverified_evidence_never_reaches_the_challenge(left,opening,code,source,supplied): {==}

def L.expiry_wins_even_when_the_code_is_correct(opening,code,source,supplied): {==}

def L.any_other_opening_is_unrelated(left,opening,code,source,supplied,distinct):
  Equal.cong(Bool,L.ChallengeEvent,same => L.compare(same,Nat.is_eq(code,supplied)),
    Nat.is_eq(opening,source),False{},distinct)

law matching_opening:
  for +opening: Nat
  for +code_matches: Bool
  {L.compare(Nat.is_eq(opening,opening),code_matches) == L.compare(True{},code_matches) : L.ChallengeEvent}

def matching_opening(opening,code_matches):
  match opening:
    case 0n: {==}
    case 1n+rest: matching_opening(rest,code_matches)

def L.an_old_code_does_not_consume_its_replacement(left,opening,code,old,distinct):
  Equal.trans(L.ChallengeEvent,L.classify(True{},1n+left,opening,code,opening,old),
    L.compare(True{},Nat.is_eq(code,old)),L.Attempt{L.WrongCode{}},
    matching_opening(opening,Nat.is_eq(code,old)),
    Equal.cong(Bool,L.ChallengeEvent,same => L.compare(True{},same),Nat.is_eq(code,old),False{},distinct))

def L.a_correct_response_confirms_while_time_remains(left,opening,code):
  match code:
    case 0n: matching_opening(opening,True{})
    case 1n+rest: L.a_correct_response_confirms_while_time_remains(left,opening,rest)

law only_an_absent_or_verifiably_idle_bot_permits_down:
  for +snapshot: L.Snapshot
  {L.permits(L.health(snapshot)) == L.quiet(snapshot) : Bool}

def only_an_absent_or_verifiably_idle_bot_permits_down(snapshot):
  match snapshot:
    case L.Absent{}: {==}
    case L.Unreadable{}: {==}
    case L.Report{False{},_,_,_}: {==}
    case L.Report{True{},0n,0n,0n}: {==}
    case L.Report{True{},0n,0n,1n+_}: {==}
    case L.Report{True{},0n,1n+_,_}: {==}
    case L.Report{True{},1n+_,_,_}: {==}

def L.both_observations_must_establish_no_work(first,last):
  +early = L.permits(L.health(first))
  +late = L.permits(L.health(last))
  Equal.trans(Bool,Bool.and(early,late),Bool.and(L.quiet(first),late),Bool.and(L.quiet(first),L.quiet(last)),
    Equal.cong(Bool,Bool,safe => Bool.and(safe,late),early,L.quiet(first),
      only_an_absent_or_verifiably_idle_bot_permits_down(first)),
    Equal.cong(Bool,Bool,safe => Bool.and(L.quiet(first),safe),late,L.quiet(last),
      only_an_absent_or_verifiably_idle_bot_permits_down(last)))
