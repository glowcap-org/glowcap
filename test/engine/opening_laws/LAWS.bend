import Base

# Pinned five-field draft. Keep the incompatible sender and receiver
# requirements observable. Neither selects a new production grammar.
type Crypto is Data:
  Ed25519Sha256{}
  Ed25519{}
  Other{}

type Hello is Data:
  Hello{version_one: Bool, crypto: Crypto, key_bytes: Nat, signature_bytes: Nat, signed_location: Bool}

type State is Data:
  Fresh{}
  Sent{}
  Heard{}
  Active{}
  Aborted{}

def send(+state: State) -> State:
  match state:
    case Fresh{}: Sent{}
    case Heard{}: Active{}
    case _: state

def valid(hello: Hello) -> Bool:
  match hello:
    case Hello{True{}, Ed25519{}, 32n, 64n, True{}}: True{}
    case _: False{}

def step(state: State, another_active: Bool, accepted: Bool) -> State:
  match state another_active accepted:
    case Fresh{} False{} True{}: Heard{}
    case Sent{} False{} True{}: Active{}
    case _ _ _: Aborted{}

def receive(state: State, another_active: Bool, hello: Hello) -> State:
  step(state, another_active, valid(hello))

def bootstrap(state: State) -> Bool:
  match state:
    case Active{}: True{}
    case _: False{}

# A symbolic transcript. Input names are ranks of already serialized
# fixed-width octets. A double digest constructor makes no injectivity claim.
type Transcript is Data:
  HashTwiceProt0Pair{first: Nat, second: Nat}

def session(+a: Nat, +b: Nat) -> Transcript:
  HashTwiceProt0Pair{Nat.min(a, b), Nat.max(a, b)}

law session_id_preimage_is_independent_of_the_initiator:
  for +a: Nat
  for +b: Nat
  {session(a,b) == session(b,a) : Transcript}

law the_draft_sender_tag_is_refused_regardless_of_signature_or_key_shape:
  for +key: Nat
  for +signature: Nat
  for +signed: Bool
  {receive(Sent{},False{},Hello{True{},Ed25519Sha256{},key,signature,signed}) == Aborted{} : State}

law either_arrival_order_installs_the_bootstrap_only_after_both_hellos:
  for +h: Hello
  for accepted: {valid(h) == True{} : Bool}
  {[bootstrap(send(Fresh{})), bootstrap(receive(Fresh{},False{},h)),
    bootstrap(send(receive(Fresh{},False{},h))), bootstrap(receive(send(Fresh{}),False{},h))] ==
    [False{},False{},True{},True{}] : List<&2, Bool>}

law another_connection_cannot_take_an_active_session:
  for +state: State
  for +h: Hello
  {[send(Active{}), receive(state, True{}, h)] == [Active{}, Aborted{}] : List<&2, State>}

law duplicate_or_post_abort_hello_is_terminal:
  for +h: Hello
  {[receive(Heard{},False{},h), receive(Active{},False{},h), receive(Aborted{},False{},h)] ==
    [Aborted{},Aborted{},Aborted{}] : List<&2, State>}

law a_bad_location_signature_is_always_refused:
  for +state: State
  {receive(state,False{},Hello{True{},Ed25519{},32n,64n,False{}}) == Aborted{} : State}

law reject_the_wrong_protocol:
  for +tag: Crypto
  {valid(Hello{False{},tag,32n,64n,True{}}) == False{} : Bool}

law valid_hello_enables_both_roles_and_replay_aborts:
  for +another: Hello
  {[receive(Sent{},False{},Hello{True{},Ed25519{},32n,64n,True{}}),
    send(receive(Fresh{},False{},Hello{True{},Ed25519{},32n,64n,True{}})),
    receive(receive(Sent{},False{},Hello{True{},Ed25519{},32n,64n,True{}}),False{},another)] ==
   [Active{}, Active{}, Aborted{}] : List<&2, State>}
