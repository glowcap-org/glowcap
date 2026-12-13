import Base

# Pinned Model.md, Value through Pass Invariant Equality. Keys are interned
# sequences of Unicode scalar values. Byte strings likewise use identities
# for complete sequences. Equality of IDs means equal length and contents
# in order. Integer -1-n and n encode all integers without negative zero.
# Float64 uses the abstract keys established in ../float64_laws.
type NumberKey is Data:
  JsonFinite{bits: Nat}
  NegativeZero{}
  Infinite{negative: Bool}
  NotANumber{}

type Atom is Data:
  Undefined{}
  Null{}
  Truth{value: Bool}
  Nonnegative{value: Nat}
  Negative{predecessor: Nat}
  Binary64{key: NumberKey}
  Unicode{scalars: Nat}
  Symbol{scalars: Nat}
  Bytes{octets: Nat}

# A target is identified by its home object, independently of the route.
# Peer labels on promises and errors stand for local representation only.
# They confer no identity or authority. The forwarding book tracks delivery.
# The settlement carried here is a finite observation, not a claim about
# when a pending promise will settle. Lists and records may nest arbitrarily.
# List spines use End/More, struct spines Empty/Field and settlements
# Pending/Fulfilled/Rejected. Induction applies to the entire tree grammar,
# including every admitted spelling of these three subtrees.
type Value is Data:
  Scalar{atom: Atom}
  Tagged{tag: Nat, payload: Value}
  Target{home: Nat, route: Nat}
  Promise{handle: Nat, outcome: Value}
  Failure{details: Nat}
  End{}
  More{item: Value, rest: Value}
  Empty{}
  Field{name: Nat, value: Value, rest: Value}
  Pending{}
  Fulfilled{value: Value}
  Rejected{reason: Value}

def send(value: Value, +peer: Nat) -> Value:
  match value:
    case Scalar{atom}: Scalar{atom}
    case Target{home, _}: Target{home, peer}
    case Failure{_}: Failure{peer}
    case Tagged{tag, payload}: Tagged{tag, send(payload, peer)}
    case Promise{_, outcome}: Promise{peer, send(outcome, peer)}
    case End{}: End{}
    case More{item, rest}: More{send(item, peer), send(rest, peer)}
    case Empty{}: Empty{}
    case Field{name, value, rest}: Field{name, send(value, peer), send(rest, peer)}
    case Pending{}: Pending{}
    case Fulfilled{value}: Fulfilled{send(value, peer)}
    case Rejected{reason}: Rejected{send(reason, peer)}

# Error details and promise identity are outside the observation. The latter
# still carries the recursively observed settlement. Target identity is its
# home object. The route is local to each receiving peer.
def observe(value: Value) -> Value:
  match value:
    case Scalar{atom}: Scalar{atom}
    case Target{home, _}: Target{home, 0n}
    case Failure{_}: Failure{0n}
    case Tagged{tag, payload}: Tagged{tag, observe(payload)}
    case Promise{_, outcome}: Promise{0n, observe(outcome)}
    case End{}: End{}
    case More{item, rest}: More{observe(item), observe(rest)}
    case Empty{}: Empty{}
    case Field{name, value, rest}: Field{name, observe(value), observe(rest)}
    case Pending{}: Pending{}
    case Fulfilled{value}: Fulfilled{observe(value)}
    case Rejected{reason}: Rejected{observe(reason)}

law passage_preserves_recursive_observations:
  for +value: Value
  for +peer: Nat
  {observe(send(value, peer)) == observe(value) : Value}

def travel(path: List<&2, Nat>, value: Value) -> Value:
  match path:
    case Nil{}: value
    case peer <> rest: travel(rest, send(value, peer))

law observations_survive_any_finite_route:
  for +path: List<&2, Nat>
  for +value: Value
  {observe(travel(path, value)) == observe(value) : Value}

law independently_routed_equal_observations_stay_equal:
  for +left: Value
  for +right: Value
  for +outbound: List<&2, Nat>
  for +returning: List<&2, Nat>
  for equal: {observe(left) == observe(right) : Value}
  {observe(travel(outbound, left)) == observe(travel(returning, right)) : Value}

# Model.md, JSON Invariants. Model the parsed range of JSON.stringify
# with surrogate-free names and strings and finite binary64 keys excluding
# negative zero. As above the induction includes arbitrary container spines.
# This is a draft requirement. Glowcap currently lacks a distinct Null.
# OutsideJson marks an inadmissible position in the projection. Including
# this sentinel makes the functions total. A JSON document has none.
type Json is Data:
  OutsideJson{}
  JsonNull{}
  JsonBoolean{truth: Bool}
  JsonNumber{key: Nat}
  JsonString{scalars: Nat}
  EmptyArray{}
  ArrayItem{item: Json, rest: Json}
  EmptyObject{}
  Property{name: Nat, value: Json, rest: Json}

def embed(document: Json) -> Value:
  match document:
    case OutsideJson{}: Scalar{Undefined{}}
    case JsonNull{}: Scalar{Null{}}
    case JsonBoolean{truth}: Scalar{Truth{truth}}
    case JsonNumber{key}: Scalar{Binary64{JsonFinite{key}}}
    case JsonString{scalars}: Scalar{Unicode{scalars}}
    case EmptyArray{}: End{}
    case ArrayItem{item, rest}: More{embed(item), embed(rest)}
    case EmptyObject{}: Empty{}
    case Property{name, value, rest}: Field{name, embed(value), embed(rest)}

law json_survives_a_route_without_erasing_properties:
  for +document: Json
  for +path: List<&2, Nat>
  {travel(path, embed(document)) == embed(document) : Value}

def project(value: Value) -> Json:
  match value:
    case Scalar{Null{}}: JsonNull{}
    case Scalar{Truth{truth}}: JsonBoolean{truth}
    case Scalar{Binary64{JsonFinite{key}}}: JsonNumber{key}
    case Scalar{Unicode{scalars}}: JsonString{scalars}
    case End{}: EmptyArray{}
    case More{item, rest}: ArrayItem{project(item), project(rest)}
    case Empty{}: EmptyObject{}
    case Field{name, item, rest}: Property{name, project(item), project(rest)}
    case _: OutsideJson{}

law a_json_document_round_trips_across_any_route:
  for +document: Json
  for +path: List<&2, Nat>
  {project(travel(path, embed(document))) == document : Json}

law non_json_numbers_stay_outside_the_projection:
  for +sign: Bool
  {[project(Scalar{Binary64{NegativeZero{}}}), project(Scalar{Binary64{Infinite{sign}}}),
    project(Scalar{Binary64{NotANumber{}}})] ==
    [OutsideJson{}, OutsideJson{}, OutsideJson{}] : List<&2, Json>}

# Model.md, Struct. Members compare pointwise by key. Adjacent exchanges
# generate all finite permutations. Exchanging identical keys is a no-op
# even outside the draft domain of structs with distinct keys.
type Lookup is Data:
  Missing{}
  Present{item: Value}

def choose(hit: Bool, value: Value, fallback: Lookup) -> Lookup:
  match hit:
    case True{}: Present{value}
    case False{}: fallback

def lookup(+query: Nat, fields: Value) -> Lookup:
  match fields:
    case Field{name, value, rest}: choose(Nat.is_eq(query, name), value, lookup(query, rest))
    case _: Missing{}

def exchange(duplicate: Bool, a: Nat, x: Value, b: Nat, y: Value, rest: Value) -> Value:
  match duplicate:
    case True{}: Field{a, x, Field{b, y, rest}}
    case False{}: Field{b, y, Field{a, x, rest}}

def transpose(index: Nat, fields: Value) -> Value:
  match index fields:
    case 0n Field{+a, x, Field{+b, y, rest}}: exchange(Nat.is_eq(a, b), a, x, b, y, rest)
    case 1n+i Field{name, value, rest}: Field{name, value, transpose(i, rest)}
    case _ other: other

def reorder(steps: List<&2, Nat>, fields: Value) -> Value:
  match steps:
    case Nil{}: fields
    case index <> rest: reorder(rest, transpose(index, fields))

law every_permutation_preserves_every_field:
  for +steps: List<&2, Nat>
  for +query: Nat
  for +fields: Value
  {lookup(query, reorder(steps, fields)) == lookup(query, fields) : Lookup}

# All Atom constructors are distinct. Recovering the entire constructor and
# payload after passage proves injectivity even for equal numeric magnitudes
# of different types, or the same sequence used as both Unicode and Symbol.
law every_atom_survives_with_its_original_type_and_contents:
  for +atom: Atom
  for +path: List<&2, Nat>
  {travel(path, Scalar{atom}) == Scalar{atom} : Value}

def atom_of(value: Value) -> Atom:
  match value:
    case Scalar{atom}: atom
    case _: Undefined{}

law equal_passed_atoms_have_the_same_original_constructor_and_payload:
  for +a: Atom
  for +b: Atom
  for +left: List<&2, Nat>
  for +right: List<&2, Nat>
  for same: {travel(left, Scalar{a}) == travel(right, Scalar{b}) : Value}
  {a == b : Atom}

# Model.md, Struct. Admission consults membership independent of the stored
# value. An own property containing Undefined is present even though JSON
# serialization would omit it.
type Insert is Data:
  Duplicate{}
  Added{fields: Value}

def insert_if_missing(found: Lookup, key: Nat, item: Value, fields: Value) -> Insert:
  match found:
    case Missing{}: Added{Field{key, item, fields}}
    case Present{_}: Duplicate{}

def insert(+key: Nat, item: Value, +fields: Value) -> Insert:
  insert_if_missing(lookup(key, fields), key, item, fields)

law inserting_a_missing_key_preserves_the_original_members:
  for +name: Nat
  for +item: Value
  for +fields: Value
  for missing: {lookup(name, fields) == Missing{} : Lookup}
  {insert(name, item, fields) == Added{Field{name, item, fields}} : Insert}

law a_present_key_cannot_be_inserted_twice_even_after_reordering:
  for +steps: List<&2, Nat>
  for +name: Nat
  for +value: Value
  for +new: Value
  for +fields: Value
  {insert(name, new, reorder(steps, Field{name, value, fields})) == Duplicate{} : Insert}

law passage_and_reordering_preserve_every_observed_member:
  for +path: List<&2, Nat>
  for +steps: List<&2, Nat>
  for +key: Nat
  for +fields: Value
  {lookup(key, reorder(steps, observe(travel(path, fields)))) ==
   lookup(key, observe(fields)) : Lookup}

law settlement_observations_preserve_the_outcome_and_not_the_handle:
  for +handle: Nat
  for +value: Value
  for +reason: Value
  for +details: Nat
  {[observe(Promise{handle, Pending{}}), observe(Promise{handle, Fulfilled{value}}),
    observe(Promise{handle, Rejected{reason}}), observe(Failure{details})] ==
   [Promise{0n, Pending{}}, Promise{0n, Fulfilled{observe(value)}},
    Promise{0n, Rejected{observe(reason)}}, Failure{0n}] : List<&2, Value>}

law a_tag_keeps_one_payload_and_a_target_keeps_its_home:
  for +path: List<&2, Nat>
  for +tag: Nat
  for +payload: Value
  for +home: Nat
  for +route: Nat
  {observe(travel(path, Tagged{tag, More{payload, More{Target{home, route}, End{}}}})) ==
   Tagged{tag, More{observe(payload), More{Target{home, 0n}, End{}}}} : Value}

# Integer. Zig stores a canonical big integer precisely outside the signed
# machine range. For i64 the exclusive limit is 2^63. The predecessor
# representation of negatives puts the lowest i64 on the small side.
type IntegerStorage is Data:
  Small{integer: Atom}
  Large{integer: Atom}

def integer(negative: Bool, rank: Nat) -> Atom:
  match negative:
    case True{}: Negative{rank}
    case False{}: Nonnegative{rank}

def store(fits: Bool, value: Atom) -> IntegerStorage:
  match fits:
    case True{}: Small{value}
    case False{}: Large{value}

def classify(limit: Nat, sign: Bool, +rank: Nat) -> IntegerStorage:
  store(Nat.is_lt(rank, limit), integer(sign, rank))

def read_integer(storage: IntegerStorage) -> Atom:
  match storage:
    case Small{value}: value
    case Large{value}: value

law either_integer_representation_retains_the_same_arithmetic_value:
  for +limit: Nat
  for +sign: Bool
  for +rank: Nat
  {read_integer(classify(limit, sign, rank)) == integer(sign, rank) : Atom}

law both_sides_of_the_signed_range_switch_at_the_same_rank:
  for +limit: Nat
  for +sign: Bool
  {[classify(1n+limit, sign, limit), classify(limit, sign, limit)] ==
   [Small{integer(sign, limit)}, Large{integer(sign, limit)}] : List<&2, IntegerStorage>}

law the_two_integer_signs_preserve_their_respective_ranks:
  for +rank: Nat
  {[integer(False{}, rank), integer(True{}, rank)] ==
   [Nonnegative{rank}, Negative{rank}] : List<&2, Atom>}

# Each hop may choose its own field order, including after a peer already
# reordered a struct. Looking up one member before the trip and sending
# only that member must give exactly the same result as looking it up at
# the destination. This checks the actual routed value, not just observe.
type Hop is Data:
  Hop{peer: Nat, exchanges: List<&2, Nat>}

def forward(hops: List<&2, Hop>, fields: Value) -> Value:
  match hops:
    case Nil{}: fields
    case Hop{peer, steps} <> rest: forward(rest, reorder(steps, send(fields, peer)))

def send_member(member: Lookup, peer: Nat) -> Lookup:
  match member:
    case Missing{}: Missing{}
    case Present{item}: Present{send(item, peer)}

def carry(hops: List<&2, Hop>, member: Lookup) -> Lookup:
  match hops:
    case Nil{}: member
    case Hop{peer, _} <> rest: carry(rest, send_member(member, peer))

law every_hop_may_reorder_fields_without_changing_any_routed_member:
  for +hops: List<&2, Hop>
  for +name: Nat
  for +fields: Value
  {lookup(name, forward(hops, fields)) == carry(hops, lookup(name, fields)) : Lookup}

# Progress must reach exchanges at every depth. Even a no-op permutation
# implementation would preserve all lookups.
type Binding is Data:
  Binding{name: Nat, item: Value}

def prepend(prefix: List<&2, Binding>, fields: Value) -> Value:
  match prefix:
    case Nil{}: fields
    case Binding{name, item} <> rest: Field{name, item, prepend(rest, fields)}

def offset(prefix: List<&2, Binding>) -> Nat:
  match prefix:
    case Nil{}: 0n
    case _ <> rest: 1n+offset(rest)

law an_exchange_reaches_the_requested_position:
  for +prefix: List<&2, Binding>
  for +a: Nat
  for +b: Nat
  for +x: Value
  for +y: Value
  for +rest: Value
  for different: {Nat.is_eq(a, b) == False{} : Bool}
  {reorder([offset(prefix)], prepend(prefix, Field{a, x, Field{b, y, rest}})) ==
    prepend(prefix, Field{b, y, Field{a, x, rest}}) : Value}
