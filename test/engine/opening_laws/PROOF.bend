import Base
import ./LAWS.bend as L

law min_swap:
  for +a: Nat
  for +b: Nat
  {Nat.min(a, b) == Nat.min(b, a) : Nat}

def min_swap(a, b):
  match a b:
    case 0n 0n: {==}
    case 0n 1n+_: {==}
    case 1n+_ 0n: {==}
    case 1n+x 1n+y:
      %min_swap(x, y) : {1n+Nat.min(x, y) == 1n+_ : Nat}
      {==}

law max_swap:
  for +a: Nat
  for +b: Nat
  {Nat.max(a, b) == Nat.max(b, a) : Nat}

def max_swap(a, b):
  match a b:
    case 0n 0n: {==}
    case 0n 1n+_: {==}
    case 1n+_ 0n: {==}
    case 1n+x 1n+y:
      %max_swap(x, y) : {1n+Nat.max(x, y) == 1n+_ : Nat}
      {==}

def L.session_id_preimage_is_independent_of_the_initiator(a, b):
  Equal.trans(L.Transcript, L.session(a, b), L.HashTwiceProt0Pair{Nat.min(b, a), Nat.max(a, b)}, L.session(b, a),
    Equal.cong(Nat, L.Transcript, x => L.HashTwiceProt0Pair{x, Nat.max(a, b)}, Nat.min(a, b), Nat.min(b, a), min_swap(a, b)),
    Equal.cong(Nat, L.Transcript, x => L.HashTwiceProt0Pair{Nat.min(b, a), x}, Nat.max(a, b), Nat.max(b, a), max_swap(a, b)))

law lower_first:
  for +low: Nat
  for +gap: Nat
  {Nat.min(low, Nat.add(low, gap)) == low : Nat}

def lower_first(low, gap):
  match low:
    case 0n: {==}
    case 1n+x:
      %lower_first(x, gap) : {1n+Nat.min(x, Nat.add(x, gap)) == 1n+_ : Nat}
      {==}

law upper_second:
  for +low: Nat
  for +gap: Nat
  {Nat.max(low, Nat.add(low, gap)) == Nat.add(low, gap) : Nat}

def upper_second(low, gap):
  match low:
    case 0n: {==}
    case 1n+x:
      %upper_second(x, gap) : {1n+Nat.max(x, Nat.add(x, gap)) == 1n+_ : Nat}
      {==}

def L.the_transcript_contains_both_identifiers_in_octet_order(low, gap):
  +high = Nat.add(low, gap)
  %lower_first(low, gap) : {L.session(low, high) == L.HashTwiceProt0Pair{_, high} : L.Transcript}
  %upper_second(low, gap) : {L.session(low, high) == L.HashTwiceProt0Pair{Nat.min(low, high), _} : L.Transcript}
  {==}

def L.the_receiver_requires_version_one_its_tag_both_widths_and_the_location_signature(version, tag, key, signature, signed):
  match version tag signed:
    case False{} _ _: {==}
    case True{} L.Ed25519Sha256{} _: {==}
    case True{} L.Other{} _: {==}
    case True{} L.Ed25519{} False{}: {==}
    case True{} L.Ed25519{} True{}: {==}

def L.either_arrival_order_installs_the_bootstrap_only_after_both_hellos(h, accepted):
  %accepted : {[False{}, L.bootstrap(L.step(L.Fresh{}, False{}, L.valid(h))), L.bootstrap(L.send(L.step(L.Fresh{}, False{}, L.valid(h)))), L.bootstrap(L.step(L.Sent{}, False{}, L.valid(h)))] ==
    [False{}, L.bootstrap(L.step(L.Fresh{}, False{}, _)), L.bootstrap(L.send(L.step(L.Fresh{}, False{}, _))), L.bootstrap(L.step(L.Sent{}, False{}, _))] : List<&2, Bool>}
  {==}

def L.another_connection_cannot_take_an_active_session(state, h):
  match state:
    case L.Fresh{}: {==}
    case L.Sent{}: {==}
    case L.Heard{}: {==}
    case L.Active{}: {==}
    case L.Aborted{}: {==}

def L.duplicate_or_post_abort_hello_is_terminal(h): {==}

def L.neither_initial_nor_aborted_sessions_expose_the_bootstrap(): {==}

law cannot_proceed_after_refusal:
  for +state: L.State
  {L.step(state, False{}, False{}) == L.Aborted{} : L.State}

def cannot_proceed_after_refusal(state):
  match state:
    case L.Fresh{}: {==}
    case L.Sent{}: {==}
    case L.Heard{}: {==}
    case L.Active{}: {==}
    case L.Aborted{}: {==}

def L.any_refused_hello_aborts_in_every_state(state, h, refused):
  Equal.trans(L.State, L.receive(state, False{}, h), L.step(state, False{}, False{}), L.Aborted{},
    Equal.cong(Bool, L.State, ok => L.step(state, False{}, ok), L.valid(h), False{}, refused),
    cannot_proceed_after_refusal(state))
