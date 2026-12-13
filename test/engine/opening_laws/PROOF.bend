import Base
import ./LAWS.bend as L

law min_swap:
  for +a: Nat
  for +b: Nat
  {Nat.min(a,b) == Nat.min(b,a) : Nat}

def min_swap(a,b):
  match a b:
    case 0n 0n: {==}
    case 0n 1n+_: {==}
    case 1n+_ 0n: {==}
    case 1n+x 1n+y:
      %min_swap(x,y) : {1n+Nat.min(x,y) == 1n+_ : Nat}
      {==}

law max_swap:
  for +a: Nat
  for +b: Nat
  {Nat.max(a,b) == Nat.max(b,a) : Nat}

def max_swap(a,b):
  match a b:
    case 0n 0n: {==}
    case 0n 1n+_: {==}
    case 1n+_ 0n: {==}
    case 1n+x 1n+y:
      %max_swap(x,y) : {1n+Nat.max(x,y) == 1n+_ : Nat}
      {==}

def L.session_id_preimage_is_independent_of_the_initiator(a,b):
  Equal.trans(L.Transcript, L.session(a,b), L.HashTwiceProt0Pair{Nat.min(b,a),Nat.max(a,b)}, L.session(b,a),
    Equal.cong(Nat,L.Transcript,x => L.HashTwiceProt0Pair{x,Nat.max(a,b)}, Nat.min(a,b), Nat.min(b,a), min_swap(a,b)),
    Equal.cong(Nat,L.Transcript,x => L.HashTwiceProt0Pair{Nat.min(b,a),x}, Nat.max(a,b), Nat.max(b,a), max_swap(a,b)))

def L.the_draft_sender_tag_is_refused_regardless_of_signature_or_key_shape(key,signature,signed): {==}

def L.either_arrival_order_installs_the_bootstrap_only_after_both_hellos(h,accepted):
  %accepted : {[False{}, L.bootstrap(L.step(L.Fresh{},False{},L.valid(h))), L.bootstrap(L.send(L.step(L.Fresh{},False{},L.valid(h)))), L.bootstrap(L.step(L.Sent{},False{},L.valid(h)))] ==
    [False{}, L.bootstrap(L.step(L.Fresh{},False{},_)), L.bootstrap(L.send(L.step(L.Fresh{},False{},_))), L.bootstrap(L.step(L.Sent{},False{},_))] : List<&2, Bool>}
  {==}

def L.another_connection_cannot_take_an_active_session(state,h):
  match state:
    case L.Fresh{}: {==}
    case L.Sent{}: {==}
    case L.Heard{}: {==}
    case L.Active{}: {==}
    case L.Aborted{}: {==}

def L.duplicate_or_post_abort_hello_is_terminal(h): {==}

def L.a_bad_location_signature_is_always_refused(state):
  match state:
    case L.Fresh{}: {==}
    case L.Sent{}: {==}
    case L.Heard{}: {==}
    case L.Active{}: {==}
    case L.Aborted{}: {==}

def L.reject_the_wrong_protocol(tag): {==}

def L.valid_hello_enables_both_roles_and_replay_aborts(another): {==}
