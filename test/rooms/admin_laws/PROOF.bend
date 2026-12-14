import Base
import ./LAWS.bend as L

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

# A reply either spends the proposal now or leaves it for the rest of
# the history. Compare the resulting suffix with the per-offer account.
def reply_step(+later: Bool, +vote: Bool, +offer: L.Proposal, +rest: List<&2, L.InboxRow>,
    empty: {L.run(rest, L.Empty{}) == L.ledger(rest) : List<&2, L.Command>},
    waiting: {L.run(rest, L.Waiting{offer}) == L.credit(L.Waiting{offer}, rest, L.ledger(rest)) : List<&2, L.Command>}) ->
    {L.release(Bool.and(later, vote), offer, L.run(rest, L.after_reply(later, offer))) ==
     L.release(L.consider(later, vote, L.consent(rest, offer)), offer, L.ledger(rest)) : List<&2, L.Command>}:
  match later:
    case False{}: waiting
    case True{}:
      Equal.cong(List<&2,L.Command>, List<&2,L.Command>, xs => L.release(vote,offer,xs),
        L.run(rest,L.Empty{}), L.ledger(rest), empty)

def L.each_delivery_contributes_only_its_next_authorized_command(history, pending):
  match history pending:
    case Nil{} L.Empty{}: {==}
    case Nil{} L.Waiting{_}: {==}
    case L.Unverified{} <> rest L.Empty{}:
      L.each_delivery_contributes_only_its_next_authorized_command(rest, L.Empty{})
    case L.Unverified{} <> rest L.Waiting{p}:
      L.each_delivery_contributes_only_its_next_authorized_command(rest, L.Waiting{p})
    case L.Presented{True{}, p} <> rest L.Empty{}:
      L.each_delivery_contributes_only_its_next_authorized_command(rest, L.Waiting{p})
    case L.Presented{True{}, p} <> rest L.Waiting{_}:
      L.each_delivery_contributes_only_its_next_authorized_command(rest, L.Waiting{p})
    case L.Reply{source, sent, left, answer} <> rest L.Waiting{p}:
      reply_step(L.later_than_offer(p, sent), L.authorize(p, source, left, answer), p, rest,
        L.each_delivery_contributes_only_its_next_authorized_command(rest, L.Empty{}),
        L.each_delivery_contributes_only_its_next_authorized_command(rest, L.Waiting{p}))
    case L.Presented{False{}, _} <> rest L.Empty{}:
      L.each_delivery_contributes_only_its_next_authorized_command(rest, L.Empty{})
    case L.Presented{False{}, _} <> rest L.Waiting{_}:
      L.each_delivery_contributes_only_its_next_authorized_command(rest, L.Empty{})
    case L.Invalidate{_} <> rest L.Empty{}:
      L.each_delivery_contributes_only_its_next_authorized_command(rest, L.Empty{})
    case L.Invalidate{_} <> rest L.Waiting{_}:
      L.each_delivery_contributes_only_its_next_authorized_command(rest, L.Empty{})
    case L.Reply{_,_,_,_} <> rest L.Empty{}:
      L.each_delivery_contributes_only_its_next_authorized_command(rest, L.Empty{})

def L.consent_releases_exactly_the_offered_command_or_nothing(action, name, role, opening, barrier, challenge, tail):
  {==}

def L.expiry_wins_even_when_the_answer_is_correct(proposal, source, answer):
  match proposal:
    case L.Proposal{_,_,_,_}: {==}

def L.no_other_opening_can_approve(command, opening, barrier, challenge, source, left, answer, distinct):
  match left:
    case 0n: {==}
    case 1n+_:
      +rest = L.matches(challenge,answer)
      Equal.cong(Bool, Bool, same => Bool.and(same,rest), Nat.is_eq(opening,source), False{}, distinct)

def L.the_delivery_barrier_separates_queued_from_later_replies(command, opening, rank, gap, challenge):
  match rank:
    case 0n:
      match gap:
        case 0n: {==}
        case 1n+_: {==}
    case 1n+prior: L.the_delivery_barrier_separates_queued_from_later_replies(command, opening, prior, gap, challenge)

def later(+barrier: Nat, +gap: Nat) -> {Nat.is_lt(barrier, Nat.add(barrier, 1n+gap)) == True{} : Bool}:
  match barrier:
    case 0n: {==}
    case 1n+prev: later(prev, gap)

def owner_yes(+opening: Nat, +challenge: L.Challenge) ->
    {Bool.and(Nat.is_eq(opening,opening), L.matches(challenge,L.Yes{})) == L.accepts_yes(challenge) : Bool}:
  match opening:
    case 0n:
      match challenge:
        case L.Plain{}: {==}
        case L.WithCode{_}: {==}
        case L.CodeOnly{_}: {==}
    case 1n+prev: owner_yes(prev, challenge)

def L.a_later_owner_yes_spends_the_proposal_but_never_releases_a_code_only_command(prior, command, opening, barrier, gap, left, challenge, rest):
  +p: L.Proposal = L.Proposal{command,opening,barrier,challenge}
  +after = Nat.is_lt(barrier, Nat.add(barrier, 1n+gap))
  +ok = L.authorize(p,opening,1n+left,L.Yes{})
  %later(barrier, gap) : {
    L.release(Bool.and(after,ok),p,L.run(rest,L.after_reply(after,p))) ==
    L.release(Bool.and(_,L.accepts_yes(challenge)),p,L.run(rest,L.after_reply(_,p))) : List<&2,L.Command>}
  %owner_yes(opening, challenge) : {
    L.release(Bool.and(after,ok),p,L.run(rest,L.after_reply(after,p))) ==
    L.release(Bool.and(after,_),p,L.run(rest,L.after_reply(after,p))) : List<&2,L.Command>}
  {==}

def L.only_an_issued_matching_code_can_substitute_for_yes(command, opening, barrier, left, issued, given):
  match opening:
    case 0n: {==}
    case 1n+prior: L.only_an_issued_matching_code_can_substitute_for_yes(command, prior, barrier, left, issued, given)

def L.deletion_ends_only_when_no_volume_remains(resumed, removal, present):
  {==}

def L.a_directory_that_stays_is_its_own_ending(resumed, removal, present):
  {==}

def same(+count: Nat) -> {Nat.is_eq(count, count) == True{} : Bool}:
  match count:
    case 0n: {==}
    case 1n+prior: same(prior)

def differ(+left: Nat, +gap: Nat) -> {Nat.is_eq(Nat.add(1n+left, 1n+gap), 1n+left) == False{} : Bool}:
  match left:
    case 0n: {==}
    case 1n+prior: differ(prior, gap)

def L.a_first_attempt_that_docker_refused_restores_the_name(count, directory):
  %same(1n+count) : {L.settle(False{}, L.Refused{}, 1n+count, 1n+count, directory) == L.retire(False{}, L.Refused{}, _, 1n+count) : L.Finish}
  {==}

def L.an_unknown_removal_never_restores_the_name(count, directory):
  %same(1n+count) : {L.settle(False{}, L.Unknown{}, 1n+count, 1n+count, directory) == L.retire(False{}, L.Unknown{}, _, 1n+count) : L.Finish}
  {==}

def L.a_refusal_after_removal_reports_what_remains(removal, left, gap, directory):
  match removal:
    case L.Refused{}:
      %differ(left, gap) : {L.settle(False{}, L.Refused{}, Nat.add(1n+left, 1n+gap), 1n+left, directory) == L.retire(False{}, L.Refused{}, _, 1n+left) : L.Finish}
      {==}
    case L.Unknown{}:
      %differ(left, gap) : {L.settle(False{}, L.Unknown{}, Nat.add(1n+left, 1n+gap), 1n+left, directory) == L.retire(False{}, L.Unknown{}, _, 1n+left) : L.Finish}
      {==}

def L.a_resumed_deletion_never_restores_the_name(removal, present, left, directory):
  {==}
