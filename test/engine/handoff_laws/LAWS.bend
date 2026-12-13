import Base

# Pinned CapTP draft, Third Party Handoffs and The bootstrap Object.
# Naturals name opaque identities. Wire validity, entropy, canonical bytes,
# actual signature verification and storage availability belong to witnesses.

def bootstrap(sent_start: Bool, received_start: Bool, position: Nat) -> Bool:
  match sent_start received_start position:
    case True{} True{} 0n: True{}
    case _ _ _: False{}

law bootstrap_is_export_zero_after_both_starts:
  for +later: Nat
  for +sent: Bool
  for +received: Bool
  {[bootstrap(True{}, True{}, 0n), bootstrap(sent, received, 1n+later),
    bootstrap(False{}, received, 0n), bootstrap(True{}, False{}, 0n)] ==
    [True{}, False{}, False{}, False{}] : List<&2, Bool>}

# A Swiss number is binary. Bound is the result of this session's lookup.
type Lookup is Data:
  Missing{}
  Unknown{}
  Bound{object: Nat}

type Outcome is Data:
  Broken{}
  Pending{}
  Fulfilled{object: Nat}

def fetch(lookup: Lookup) -> Outcome:
  match lookup:
    case Bound{object}: Fulfilled{object}
    case _: Broken{}

law fetch_grants_only_the_registered_object:
  for +object: Nat
  {[fetch(Missing{}), fetch(Unknown{}), fetch(Bound{object})] ==
    [Broken{}, Broken{}, Fulfilled{object}] : List<&2, Outcome>}

# A foreign reference crosses from the Gifter-Exporter session to the
# Gifter-Receiver session. Each endpoint names a session and its public side.
type Give is Data:
  Give{receiver_key: Nat, exporter: Nat, gifter_endpoint: Nat, gift: Nat}

type Transfer is Data:
  Unavailable{}
  SendBoth{deposit_id: Nat, reference: Nat, signed_give: Give}

# A successful preparation has a fresh 32-byte ID and the Gifter-Exporter
# signature. SendBoth schedules a deposit-gift tell and replaces the foreign
# reference in the receiver's message with that signed give.
def prepare(ready: Bool, +gift: Nat, reference: Nat, key: Nat, location: Nat, gifter: Nat) -> Transfer:
  match ready:
    case True{}: SendBoth{gift, reference, Give{key, location, gifter, gift}}
    case False{}: Unavailable{}

law both_messages_share_the_fresh_id_or_neither_is_published:
  for +gift: Nat
  for +reference: Nat
  for +key: Nat
  for +location: Nat
  for +gifter: Nat
  {[prepare(True{}, gift, reference, key, location, gifter),
    prepare(False{}, gift, reference, key, location, gifter)] ==
    [SendBoth{gift, reference, Give{key, location, gifter, gift}}, Unavailable{}] : List<&2, Transfer>}

# The receiver checks only its Gifter-Receiver key. On a match it makes a
# promise and sends withdraw-gift to the exporter, opening a route if needed.
type Reception is Data:
  WrongReceiver{}
  Withdraw{receiving_endpoint: Nat, count: Nat, signed_give: Give}

def route(matches: Bool, endpoint: Nat, count: Nat, give: Give) -> Reception:
  match matches:
    case True{}: Withdraw{endpoint, count, give}
    case False{}: WrongReceiver{}

def receive(local_key: Nat, endpoint: Nat, count: Nat, +give: Give) -> Reception:
  match give:
    case Give{key, _, _, _}:
      route(Nat.is_eq(local_key, key), endpoint, count, give)

law the_designated_receiver_wraps_the_original_give:
  for +key: Nat
  for +exporter: Nat
  for +gifter: Nat
  for +gift: Nat
  for +receiver: Nat
  for +count: Nat
  {receive(key, receiver, count, Give{key, exporter, gifter, gift}) ==
    Withdraw{receiver, count, Give{key, exporter, gifter, gift}} : Reception}

law another_receiver_cannot_claim_the_give:
  for +local: Nat
  for +key: Nat
  for +exporter: Nat
  for +gifter: Nat
  for +gift: Nat
  for +receiver: Nat
  for +count: Nat
  for different: {Nat.is_eq(local, key) == False{} : Bool}
  {receive(local, receiver, count, Give{key, exporter, gifter, gift}) == WrongReceiver{} : Reception}

# At the exporter, signer is the verified key of a signature over the
# complete canonical record, including its nested envelope if present.
type Seal is Data:
  Invalid{}
  Verified{signer: Nat}

def verifies(expected: Nat, seal: Seal) -> Bool:
  match seal:
    case Invalid{}: False{}
    case Verified{signer}: Nat.is_eq(expected, signer)

# The inner key comes from the Gifter-Exporter session. The outer key
# comes from the signed give, even on a different Exporter-Receiver route.
def signatures(gifter_key: Nat, give: Give, inner: Seal, outer: Seal) -> Bool:
  match give:
    case Give{receiver_key, _, _, _}:
      Bool.and(verifies(gifter_key, inner), verifies(receiver_key, outer))

law both_signers_must_match_their_respective_keys:
  for +gifter_key: Nat
  for +receiver_key: Nat
  for +exporter: Nat
  for +gifter: Nat
  for +gift: Nat
  for +inner: Seal
  for +outer: Seal
  {signatures(gifter_key, Give{receiver_key, exporter, gifter, gift}, inner, outer) ==
    Bool.and(verifies(gifter_key, inner), verifies(receiver_key, outer)) : Bool}

law a_seal_has_no_authority_for_another_key:
  for +key: Nat
  for +other: Nat
  for different: {Nat.is_eq(key, other) == False{} : Bool}
  {[verifies(key, Verified{key}), verifies(key, Invalid{}), verifies(key, Verified{other})] ==
    [True{}, False{}, False{}] : List<&2, Bool>}

# Replay state belongs to a single Exporter-Receiver session, across gifts.
# The pinned draft permits unused lower counts. Both running profiles use
# the stricter Goblins high-water rule until the certificate cutover.
def unused(+count: Nat, history: List<&2, Nat>) -> Bool:
  match history:
    case Nil{}: True{}
    case seen <> rest: Bool.and(Bool.not(Nat.is_eq(count, seen)), unused(count, rest))

def increasing(+count: Nat, history: List<&2, Nat>) -> Bool:
  match history:
    case Nil{}: True{}
    case last <> _: Nat.is_lt(last, count)

law replay_fails_at_any_depth:
  for +count: Nat
  for +later: List<&2, Nat>
  for +earlier: List<&2, Nat>
  {unused(count, List.append(&2, Nat, later, count <> earlier)) == False{} : Bool}

# For arbitrary strictly ordered ranks, the high-water rule breaks the
# draft's second step. The third claim repeats the original higher rank.
law the_draft_takes_higher_then_lower_and_refuses_the_repeated_higher_count:
  for +low: Nat
  for +gap: Nat
  {[unused(Nat.add(low, 1n+gap), Nil{}), unused(low, [Nat.add(low, 1n+gap)]),
    unused(Nat.add(low, 1n+gap), [low, Nat.add(low, 1n+gap)]),
    increasing(low, [Nat.add(low, 1n+gap)])] ==
    [True{}, True{}, False{}, False{}] : List<&2, Bool>}

# A row represents one deposit incarnation at (Gifter-Exporter endpoint,
# gift ID). Re-depositing an ID is a separate incarnation in Glowcap.
# Waiting retains the promise to settle on the later deposit.
type Row is Data:
  Empty{}
  Deposited{object: Nat}
  Waiting{promise: Nat}
  Spent{}

type Effect is Data:
  Stored{}
  Answer{promise: Nat, result: Outcome}

type Step is Data:
  Step{row: Row, effect: Effect}

def deposit(row: Row, object: Nat) -> Step:
  match row:
    case Waiting{promise}: Step{Spent{}, Answer{promise, Fulfilled{object}}}
    case _: Step{Deposited{object}, Stored{}}

def claim(row: Row, +promise: Nat) -> Step:
  match row:
    case Empty{}: Step{Waiting{promise}, Answer{promise, Pending{}}}
    case Deposited{object}: Step{Spent{}, Answer{promise, Fulfilled{object}}}
    case Waiting{first}: Step{Waiting{first}, Answer{promise, Broken{}}}
    case Spent{}: Step{Spent{}, Answer{promise, Broken{}}}

def after(step: Step) -> Row:
  match step:
    case Step{row, _}: row

law deposit_and_authorized_claim_commute_at_settlement:
  for +promise: Nat
  for +object: Nat
  {[claim(Empty{}, promise), deposit(after(claim(Empty{}, promise)), object),
    claim(after(deposit(Empty{}, object)), promise)] ==
    [Step{Waiting{promise}, Answer{promise, Pending{}}},
     Step{Spent{}, Answer{promise, Fulfilled{object}}},
     Step{Spent{}, Answer{promise, Fulfilled{object}}}] : List<&2, Step>}

def more_claims(requests: List<&2, Nat>, row: Row) -> Row:
  match requests:
    case Nil{}: row
    case next <> rest: more_claims(rest, after(claim(row, next)))

law later_claims_cannot_displace_the_waiter_or_reuse_a_spent_gift:
  for +first: Nat
  for +later: List<&2, Nat>
  for +promise: Nat
  {[claim(more_claims(later, Waiting{first}), promise),
    claim(more_claims(later, Spent{}), promise)] ==
    [Step{Waiting{first}, Answer{promise, Broken{}}},
     Step{Spent{}, Answer{promise, Broken{}}}] : List<&2, Step>}

# The exporter compares the signed Gifter-Exporter endpoint and gift ID
# against the row, and the signed receiving endpoint against the live
# Exporter-Receiver session. Endpoints include the side, not just its ID.
def matches(give: Give, receiving: Nat, gifter: Nat, gift: Nat, receiver: Nat) -> Bool:
  match give:
    case Give{_, _, origin, id}:
      Bool.and(Nat.is_eq(origin, gifter), Bool.and(Nat.is_eq(id, gift), Nat.is_eq(receiving, receiver)))

law a_gift_is_scoped_to_its_gifter_and_the_redeeming_route:
  for +key: Nat
  for +location: Nat
  for +origin: Nat
  for +id: Nat
  for +receiving: Nat
  for +gifter: Nat
  for +gift: Nat
  for +receiver: Nat
  {matches(Give{key, location, origin, id}, receiving, gifter, gift, receiver) ==
    Bool.and(Nat.is_eq(origin, gifter), Bool.and(Nat.is_eq(id, gift), Nat.is_eq(receiving, receiver))) : Bool}

type Admission is Data:
  Admission{history: List<&2, Nat>, step: Step}

# The gate takes the results of matches, signatures and unused. Its
# successful transition records the count even if the deposit is pending.
def withdraw(scoped: Bool, signed: Bool, fresh: Bool, +history: List<&2, Nat>,
             count: Nat, +row: Row, +promise: Nat) -> Admission:
  match scoped signed fresh:
    case True{} True{} True{}: Admission{count <> history, claim(row, promise)}
    case _ _ _: Admission{history, Step{row, Answer{promise, Broken{}}}}

law failure_breaks_only_the_requesting_promise:
  for +history: List<&2, Nat>
  for +count: Nat
  for +row: Row
  for +promise: Nat
  for +signed: Bool
  for +fresh: Bool
  {[withdraw(False{}, signed, fresh, history, count, row, promise),
    withdraw(True{}, False{}, fresh, history, count, row, promise),
    withdraw(True{}, True{}, False{}, history, count, row, promise)] ==
    [Admission{history, Step{row, Answer{promise, Broken{}}}},
     Admission{history, Step{row, Answer{promise, Broken{}}}},
     Admission{history, Step{row, Answer{promise, Broken{}}}}] : List<&2, Admission>}

law an_authorized_withdrawal_records_its_count_before_waiting:
  for +history: List<&2, Nat>
  for +count: Nat
  for +promise: Nat
  for +object: Nat
  {[withdraw(True{}, True{}, True{}, history, count, Empty{}, promise),
    withdraw(True{}, True{}, True{}, history, count, Deposited{object}, promise)] ==
    [Admission{count <> history, Step{Waiting{promise}, Answer{promise, Pending{}}}},
     Admission{count <> history, Step{Spent{}, Answer{promise, Fulfilled{object}}}}] : List<&2, Admission>}

# Compose the checks over an actual withdrawal. The gifter key comes from
# the live session identified by the give. The receiving endpoint is the
# one on which this request arrived.
type Exporter is Data:
  Exporter{gifter_key: Nat, gifter: Nat, gift: Nat, receiver: Nat}

def redeem(exporter: Exporter, request: Reception, inner: Seal, outer: Seal,
           +history: List<&2, Nat>, row: Row, promise: Nat) -> Admission:
  match exporter request:
    case _ WrongReceiver{}: Admission{history, Step{row, Answer{promise, Broken{}}}}
    case Exporter{key, gifter, gift, receiver} Withdraw{endpoint, +count, +give}:
      withdraw(matches(give, endpoint, gifter, gift, receiver), signatures(key, give, inner, outer),
        unused(count, history), history, count, row, promise)

law replay_cannot_release_any_gift_in_the_same_session:
  for +exporter: Exporter
  for +give: Give
  for +endpoint: Nat
  for +count: Nat
  for +inner: Seal
  for +outer: Seal
  for +later: List<&2, Nat>
  for +earlier: List<&2, Nat>
  for +row: Row
  for +promise: Nat
  {redeem(exporter, Withdraw{endpoint, count, give}, inner, outer,
     List.append(&2, Nat, later, count <> earlier), row, promise) ==
    Admission{List.append(&2, Nat, later, count <> earlier), Step{row, Answer{promise, Broken{}}}} : Admission}

law a_first_valid_withdrawal_claims_the_named_row:
  for +key: Nat
  for +origin: Nat
  for +gift: Nat
  for +endpoint: Nat
  for +recipient: Nat
  for +location: Nat
  for +count: Nat
  for +row: Row
  for +promise: Nat
  {redeem(Exporter{key, origin, gift, endpoint},
    Withdraw{endpoint, count, Give{recipient, location, origin, gift}},
    Verified{key}, Verified{recipient}, Nil{}, row, promise) ==
    Admission{[count], claim(row, promise)} : Admission}

# Compare the composed exporter against the all-or-nothing rule. In
# particular, omitting either check when calling withdraw must fail here.
def decision(authorized: Bool, +history: List<&2, Nat>, count: Nat, row: Row, promise: Nat) -> Admission:
  match authorized:
    case True{}: Admission{count <> history, claim(row, promise)}
    case False{}: Admission{history, Step{row, Answer{promise, Broken{}}}}

law the_exporter_requires_both_sessions_both_seals_and_a_fresh_count:
  for +key: Nat
  for +origin: Nat
  for +gift: Nat
  for +receiver: Nat
  for +endpoint: Nat
  for +count: Nat
  for +give: Give
  for +inner: Seal
  for +outer: Seal
  for +history: List<&2, Nat>
  for +row: Row
  for +promise: Nat
  {redeem(Exporter{key, origin, gift, receiver}, Withdraw{endpoint, count, give},
     inner, outer, history, row, promise) ==
    decision(Bool.and(matches(give, endpoint, origin, gift, receiver),
      Bool.and(signatures(key, give, inner, outer), unused(count, history))), history, count, row, promise) : Admission}
