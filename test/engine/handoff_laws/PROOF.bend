import Base
import ./LAWS.bend as L

def L.bootstrap_is_export_zero_after_both_starts(later, sent, received):
  match sent received:
    case False{} False{}: {==}
    case True{} False{}: {==}
    case False{} True{}: {==}
    case True{} True{}: {==}

def L.fetch_grants_only_the_registered_object(object): {==}

def L.both_messages_share_the_fresh_id_or_neither_is_published(gift, reference, key, location, gifter): {==}

law reflexive:
  for +key: Nat
  {Nat.is_eq(key, key) == True{} : Bool}

def reflexive(key):
  match key:
    case 0n: {==}
    case 1n+rest: reflexive(rest)

def L.the_designated_receiver_wraps_the_original_give(key, exporter, gifter, gift, receiver, count):
  %reflexive(key) : {L.route(Nat.is_eq(key, key), receiver, count, L.Give{key, exporter, gifter, gift}) ==
    L.route(_, receiver, count, L.Give{key, exporter, gifter, gift}) : L.Reception}
  {==}

def L.another_receiver_cannot_claim_the_give(local, key, exporter, gifter, gift, receiver, count, different):
  %different : {L.route(Nat.is_eq(local, key), receiver, count, L.Give{key, exporter, gifter, gift}) ==
    L.route(_, receiver, count, L.Give{key, exporter, gifter, gift}) : L.Reception}
  {==}

def L.both_signers_must_match_their_respective_keys(gifter_key, receiver_key, exporter, gifter, gift, inner, outer): {==}

def L.a_seal_has_no_authority_for_another_key(key, other, different):
  %reflexive(key) : {[Nat.is_eq(key, key), False{}, Nat.is_eq(key, other)] ==
    [_, False{}, False{}] : List<&2, Bool>}
  %different : {[Nat.is_eq(key, key), False{}, Nat.is_eq(key, other)] == [Nat.is_eq(key, key), False{}, _] : List<&2, Bool>}
  {==}

law both_need_success:
  for +first: Bool
  {Bool.and(first, False{}) == False{} : Bool}

def both_need_success(first):
  match first:
    case True{}: {==}
    case False{}: {==}

def L.replay_fails_at_any_depth(count, later, earlier):
  match later:
    case Nil{}:
      %reflexive(count) : {Bool.and(Bool.not(Nat.is_eq(count, count)), L.unused(count, earlier)) ==
        Bool.and(Bool.not(_), L.unused(count, earlier)) : Bool}
      {==}
    case seen <> rest:
      +fresh = Bool.not(Nat.is_eq(count, seen))
      +history = List.append(&2, Nat, rest, count <> earlier)
      Equal.trans(Bool, Bool.and(fresh, L.unused(count, history)), Bool.and(fresh, False{}), False{},
        Equal.cong(Bool, Bool, b => Bool.and(fresh, b), L.unused(count, history), False{},
          L.replay_fails_at_any_depth(count, rest, earlier)), both_need_success(fresh))

def L.the_draft_takes_higher_then_lower_and_refuses_the_repeated_higher_count(low, gap):
  match low:
    case 0n:
      %L.replay_fails_at_any_depth(1n+gap, [0n], Nil{}) : {
        [True{}, True{}, L.unused(1n+gap, [0n, 1n+gap]), False{}] == [True{}, True{}, _, False{}] : List<&2, Bool>}
      {==}
    case 1n+rest: L.the_draft_takes_higher_then_lower_and_refuses_the_repeated_higher_count(rest, gap)

def L.deposit_and_authorized_claim_commute_at_settlement(promise, object): {==}

def L.later_claims_cannot_displace_the_waiter_or_reuse_a_spent_gift(first, later, promise):
  match later:
    case Nil{}: {==}
    case _ <> rest: L.later_claims_cannot_displace_the_waiter_or_reuse_a_spent_gift(first, rest, promise)

def L.a_gift_is_scoped_to_its_gifter_and_the_redeeming_route(key, location, origin, id, receiving, gifter, gift, receiver):
  {==}

def L.failure_breaks_only_the_requesting_promise(history, count, row, promise, signed, fresh):
  match signed fresh:
    case True{} True{}: {==}
    case True{} False{}: {==}
    case False{} True{}: {==}
    case False{} False{}: {==}

def L.an_authorized_withdrawal_records_its_count_before_waiting(history, count, promise, object): {==}

law stale_refused:
  for +scoped: Bool
  for +signed: Bool
  for +history: List<&2, Nat>
  for +count: Nat
  for +row: L.Row
  for +promise: Nat
  {L.withdraw(scoped, signed, False{}, history, count, row, promise) ==
    L.Admission{history, L.Step{row, L.Answer{promise, L.Broken{}}}} : L.Admission}

def stale_refused(scoped, signed, history, count, row, promise):
  match scoped signed:
    case True{} True{}: {==}
    case True{} False{}: {==}
    case False{} True{}: {==}
    case False{} False{}: {==}

def L.replay_cannot_release_any_gift_in_the_same_session(exporter, give, endpoint, count, inner, outer,
                                                       later, earlier, row, promise):
  match exporter:
    case L.Exporter{key, gifter, gift, receiver}:
      +history = List.append(&2, Nat, later, count <> earlier)
      +scoped = L.matches(give, endpoint, gifter, gift, receiver)
      +signed = L.signatures(key, give, inner, outer)
      Equal.trans(L.Admission,
        L.withdraw(scoped, signed, L.unused(count, history), history, count, row, promise),
        L.withdraw(scoped, signed, False{}, history, count, row, promise),
        L.Admission{history, L.Step{row, L.Answer{promise, L.Broken{}}}},
        Equal.cong(Bool, L.Admission, fresh => L.withdraw(scoped, signed, fresh, history, count, row, promise),
          L.unused(count, history), False{}, L.replay_fails_at_any_depth(count, later, earlier)),
        stale_refused(scoped, signed, history, count, row, promise))

law all_equal:
  for +a: Nat
  for +b: Nat
  {Bool.and(Nat.is_eq(a, a), Nat.is_eq(b, b)) == True{} : Bool}

def all_equal(a, b):
  %reflexive(a) : {Bool.and(Nat.is_eq(a, a), Nat.is_eq(b, b)) == Bool.and(_, True{}) : Bool}
  %reflexive(b) : {Bool.and(Nat.is_eq(a, a), Nat.is_eq(b, b)) == Bool.and(Nat.is_eq(a, a), _) : Bool}
  {==}

def L.a_first_valid_withdrawal_claims_the_named_row(key, origin, gift, endpoint, recipient, location,
                                                     count, row, promise):
  +names = Bool.and(Nat.is_eq(gift, gift), Nat.is_eq(endpoint, endpoint))
  +scope = Bool.and(Nat.is_eq(origin, origin), names)
  +signed = Bool.and(Nat.is_eq(key, key), Nat.is_eq(recipient, recipient))
  %all_equal(key, recipient) : {
    L.withdraw(scope, signed, True{}, Nil{}, count, row, promise) ==
    L.withdraw(True{}, _, True{}, Nil{}, count, row, promise) : L.Admission}
  %reflexive(origin) : {
    L.withdraw(scope, signed, True{}, Nil{}, count, row, promise) ==
    L.withdraw(Bool.and(_, True{}), signed, True{}, Nil{}, count, row, promise) : L.Admission}
  %all_equal(gift, endpoint) : {
    L.withdraw(scope, signed, True{}, Nil{}, count, row, promise) ==
    L.withdraw(Bool.and(Nat.is_eq(origin, origin), _), signed, True{}, Nil{}, count, row, promise) : L.Admission}
  {==}

law gate_matches_decision:
  for +scope: Bool
  for +signed: Bool
  for +fresh: Bool
  for +history: List<&2, Nat>
  for +count: Nat
  for +row: L.Row
  for +promise: Nat
  {L.withdraw(scope, signed, fresh, history, count, row, promise) ==
    L.decision(Bool.and(scope, Bool.and(signed, fresh)), history, count, row, promise) : L.Admission}

def gate_matches_decision(scope, signed, fresh, history, count, row, promise):
  match scope signed fresh:
    case False{} _ _: {==}
    case True{} False{} _: {==}
    case True{} True{} False{}: {==}
    case True{} True{} True{}: {==}

def L.the_exporter_requires_both_sessions_both_seals_and_a_fresh_count(key, origin, gift, receiver,
                                                                      endpoint, count, give, inner, outer,
                                                                      history, row, promise):
  gate_matches_decision(L.matches(give, endpoint, origin, gift, receiver),
    L.signatures(key, give, inner, outer), L.unused(count, history), history, count, row, promise)
