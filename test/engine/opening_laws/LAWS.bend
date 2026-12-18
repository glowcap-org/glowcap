import Base

# Pinned six-field draft. Nat models the decoded unsigned size in bytes.
# The sender and receiver disagree on the tag. Neither selects a new
# production grammar.
type Crypto is Data:
  Ed25519Sha256{}
  Ed25519{}
  Other{}

type Hello is Data:
  Hello{version_one: Bool, crypto: Crypto, max_bytes: Nat, key_bytes: Nat, signature_bytes: Nat, signed_location: Bool}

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
    case Hello{True{}, Ed25519{}, limit, key, signature, True{}}:
      Bool.and(Nat.is_lt(0n, limit), Bool.and(Nat.is_eq(key, 32n), Nat.is_eq(signature, 64n)))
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

# A symmetric transcript alone could discard one or both identifiers.
# The gap includes zero, so this also fixes the equal-identifier case.
law the_transcript_contains_both_identifiers_in_octet_order:
  for +low: Nat
  for +gap: Nat
  {session(low, Nat.add(low, gap)) == HashTwiceProt0Pair{low, Nat.add(low, gap)} : Transcript}

law session_id_preimage_is_independent_of_the_initiator:
  for +a: Nat
  for +b: Nat
  {session(a, b) == session(b, a) : Transcript}

# The sender specifies Ed25519_SHA256. The receiving rule accepts only
# Ed25519, so the literal draft sender cannot satisfy it.
def receiver_tag(tag: Crypto) -> Bool:
  match tag:
    case Ed25519{}: True{}
    case _: False{}

law the_receiver_requires_version_tag_positive_limit_widths_and_signature:
  for +version: Bool
  for +tag: Crypto
  for +limit: Nat
  for +key: Nat
  for +signature: Nat
  for +signed: Bool
  {valid(Hello{version, tag, limit, key, signature, signed}) ==
    Bool.and(version, Bool.and(receiver_tag(tag),
      Bool.and(signed, Bool.and(Nat.is_lt(0n, limit),
        Bool.and(Nat.is_eq(key, 32n), Nat.is_eq(signature, 64n)))))) : Bool}

law either_arrival_order_installs_the_bootstrap_only_after_both_hellos:
  for +h: Hello
  for accepted: {valid(h) == True{} : Bool}
  {[bootstrap(send(Fresh{})), bootstrap(receive(Fresh{}, False{}, h)),
    bootstrap(send(receive(Fresh{}, False{}, h))), bootstrap(receive(send(Fresh{}), False{}, h))] ==
    [False{}, False{}, True{}, True{}] : List<&2, Bool>}

law another_connection_cannot_take_an_active_session:
  for +state: State
  for +h: Hello
  {[send(Active{}), receive(state, True{}, h)] == [Active{}, Aborted{}] : List<&2, State>}

law duplicate_or_post_abort_hello_is_terminal:
  for +h: Hello
  {[receive(Heard{}, False{}, h), receive(Active{}, False{}, h),
    receive(Aborted{}, False{}, h), send(Aborted{})] ==
    [Aborted{}, Aborted{}, Aborted{}, Aborted{}] : List<&2, State>}

law neither_initial_nor_aborted_sessions_expose_the_bootstrap:
  {[bootstrap(Fresh{}), bootstrap(Aborted{})] == [False{}, False{}] : List<&2, Bool>}

law any_refused_hello_aborts_in_every_state:
  for +state: State
  for +h: Hello
  for refused: {valid(h) == False{} : Bool}
  {receive(state, False{}, h) == Aborted{} : State}
