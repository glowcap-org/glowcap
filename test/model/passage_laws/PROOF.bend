import Base
import ./LAWS.bend as L

def L.passage_preserves_recursive_observations(value, peer):
  match value:
    case L.Scalar{atom}: {==}
    case L.Target{home, _}: {==}
    case L.Failure{_}: {==}
    case L.Tagged{tag, payload}:
      %L.passage_preserves_recursive_observations(payload, peer) : {
        L.Tagged{tag, L.observe(L.send(payload, peer))} ==
        L.Tagged{tag, _} : L.Value}
      {==}
    case L.Promise{_, outcome}:
      %L.passage_preserves_recursive_observations(outcome, peer) : {
        L.Promise{0n, L.observe(L.send(outcome, peer))} ==
        L.Promise{0n, _} : L.Value}
      {==}
    case L.End{}: {==}
    case L.More{item, rest}:
      %L.passage_preserves_recursive_observations(item, peer) : {
        L.More{L.observe(L.send(item, peer)), L.observe(L.send(rest, peer))} ==
        L.More{_, L.observe(rest)} : L.Value}
      %L.passage_preserves_recursive_observations(rest, peer) : {
        L.More{L.observe(L.send(item, peer)), L.observe(L.send(rest, peer))} ==
        L.More{L.observe(L.send(item, peer)), _} : L.Value}
      {==}
    case L.Empty{}: {==}
    case L.Field{name, value, rest}:
      %L.passage_preserves_recursive_observations(value, peer) : {
        L.Field{name, L.observe(L.send(value, peer)), L.observe(L.send(rest, peer))} ==
        L.Field{name, _, L.observe(rest)} : L.Value}
      %L.passage_preserves_recursive_observations(rest, peer) : {
        L.Field{name, L.observe(L.send(value, peer)), L.observe(L.send(rest, peer))} ==
        L.Field{name, L.observe(L.send(value, peer)), _} : L.Value}
      {==}
    case L.Pending{}: {==}
    case L.Fulfilled{value}:
      %L.passage_preserves_recursive_observations(value, peer) : {
        L.Fulfilled{L.observe(L.send(value, peer))} ==
        L.Fulfilled{_} : L.Value}
      {==}
    case L.Rejected{reason}:
      %L.passage_preserves_recursive_observations(reason, peer) : {
        L.Rejected{L.observe(L.send(reason, peer))} ==
        L.Rejected{_} : L.Value}
      {==}

def L.observations_survive_any_finite_route(path, value):
  match path:
    case Nil{}: {==}
    case peer <> rest:
      Equal.trans(L.Value, L.observe(L.travel(rest, L.send(value, peer))),
        L.observe(L.send(value, peer)), L.observe(value),
        L.observations_survive_any_finite_route(rest, L.send(value, peer)),
        L.passage_preserves_recursive_observations(value, peer))

def L.independently_routed_equal_observations_stay_equal(left, right, outbound, returning, equal):
  Equal.trans(L.Value,
    L.observe(L.travel(outbound, left)), L.observe(left), L.observe(L.travel(returning, right)),
    L.observations_survive_any_finite_route(outbound, left),
    Equal.trans(L.Value, L.observe(left), L.observe(right), L.observe(L.travel(returning, right)),
      equal, Equal.sym(L.Value, L.observe(L.travel(returning, right)), L.observe(right),
        L.observations_survive_any_finite_route(returning, right))))

law send_json:
  for +document: L.Json
  for +peer: Nat
  {L.send(L.embed(document), peer) == L.embed(document) : L.Value}

def send_json(document, peer):
  match document:
    case L.OutsideJson{}: {==}
    case L.JsonNull{}: {==}
    case L.JsonBoolean{_}: {==}
    case L.JsonNumber{_}: {==}
    case L.JsonString{_}: {==}
    case L.EmptyArray{}: {==}
    case L.EmptyObject{}: {==}
    case L.ArrayItem{item, rest}:
      %send_json(item, peer) : {
        L.More{L.send(L.embed(item), peer), L.send(L.embed(rest), peer)} ==
        L.More{_, L.embed(rest)} : L.Value}
      %send_json(rest, peer) : {
        L.More{L.send(L.embed(item), peer), L.send(L.embed(rest), peer)} ==
        L.More{L.send(L.embed(item), peer), _} : L.Value}
      {==}
    case L.Property{name, value, rest}:
      %send_json(value, peer) : {
        L.Field{name, L.send(L.embed(value), peer), L.send(L.embed(rest), peer)} ==
        L.Field{name, _, L.embed(rest)} : L.Value}
      %send_json(rest, peer) : {
        L.Field{name, L.send(L.embed(value), peer), L.send(L.embed(rest), peer)} ==
        L.Field{name, L.send(L.embed(value), peer), _} : L.Value}
      {==}

def L.json_survives_a_route_without_erasing_properties(document, path):
  match path:
    case Nil{}: {==}
    case peer <> rest:
      Equal.trans(L.Value,
        L.travel(rest, L.send(L.embed(document), peer)),
        L.travel(rest, L.embed(document)), L.embed(document),
        Equal.cong(L.Value, L.Value, v => L.travel(rest, v),
          L.send(L.embed(document), peer), L.embed(document), send_json(document, peer)),
        L.json_survives_a_route_without_erasing_properties(document, rest))

law round_trip:
  for +document: L.Json
  {L.project(L.embed(document)) == document : L.Json}

def round_trip(document):
  match document:
    case L.OutsideJson{}: {==}
    case L.JsonNull{}: {==}
    case L.JsonBoolean{_}: {==}
    case L.JsonNumber{_}: {==}
    case L.JsonString{_}: {==}
    case L.EmptyArray{}: {==}
    case L.EmptyObject{}: {==}
    case L.ArrayItem{item, rest}:
      %round_trip(item) : {
        L.ArrayItem{L.project(L.embed(item)), L.project(L.embed(rest))} ==
        L.ArrayItem{_, rest} : L.Json}
      %round_trip(rest) : {
        L.ArrayItem{L.project(L.embed(item)), L.project(L.embed(rest))} ==
        L.ArrayItem{L.project(L.embed(item)), _} : L.Json}
      {==}
    case L.Property{name, value, rest}:
      %round_trip(value) : {
        L.Property{name, L.project(L.embed(value)), L.project(L.embed(rest))} ==
        L.Property{name, _, rest} : L.Json}
      %round_trip(rest) : {
        L.Property{name, L.project(L.embed(value)), L.project(L.embed(rest))} ==
        L.Property{name, L.project(L.embed(value)), _} : L.Json}
      {==}

def L.a_json_document_round_trips_across_any_route(document, path):
  Equal.trans(L.Json,
    L.project(L.travel(path, L.embed(document))), L.project(L.embed(document)), document,
    Equal.cong(L.Value, L.Json, v => L.project(v), L.travel(path, L.embed(document)), L.embed(document),
      L.json_survives_a_route_without_erasing_properties(document, path)),
    round_trip(document))

def L.non_json_numbers_stay_outside_the_projection(sign): {==}

# A lookup can hit both adjacent entries only if their keys coincide.
law simultaneous_hits_require_a_duplicate:
  for +query: Nat
  for +a: Nat
  for +b: Nat
  {Bool.and(Bool.and(Nat.is_eq(query, a), Nat.is_eq(query, b)), Bool.not(Nat.is_eq(a, b))) ==
    False{} : Bool}

def right_miss(hit: Bool) -> {Bool.and(Bool.and(hit, False{}), True{}) == False{} : Bool}:
  match hit:
    case True{}: {==}
    case False{}: {==}

def simultaneous_hits_require_a_duplicate(query, a, b):
  match query a b:
    case 0n 0n 0n: {==}
    case 0n 0n 1n+_: {==}
    case 0n 1n+_ _: {==}
    case 1n+_ 0n _: {==}
    case 1n+q 1n+x 0n: right_miss(Nat.is_eq(q, x))
    case 1n+q 1n+x 1n+y: simultaneous_hits_require_a_duplicate(q, x, y)

law distinct_bindings_commute:
  for +first: Bool
  for +second: Bool
  for +x: L.Value
  for +y: L.Value
  for +rest: L.Lookup
  for apart: {Bool.and(Bool.and(first, second), True{}) == False{} : Bool}
  {L.choose(second, y, L.choose(first, x, rest)) ==
   L.choose(first, x, L.choose(second, y, rest)) : L.Lookup}

def distinct_bindings_commute(first, second, x, y, rest, apart):
  match first second:
    case False{} False{}: {==}
    case False{} True{}: {==}
    case True{} False{}: {==}
    case True{} True{}:
      Equal.cong(Bool, L.Lookup, hit => L.choose(hit, y, L.Present{x}), True{}, False{}, apart)

law two_fields:
  for +duplicate: Bool
  for +q: Nat
  for +a: Nat
  for +x: L.Value
  for +b: Nat
  for +y: L.Value
  for +rest: L.Value
  for apart: {Bool.and(Bool.and(Nat.is_eq(q, a), Nat.is_eq(q, b)), Bool.not(duplicate)) ==
    False{} : Bool}
  {L.lookup(q, L.exchange(duplicate, a, x, b, y, rest)) ==
   L.lookup(q, L.Field{a, x, L.Field{b, y, rest}}) : L.Lookup}

def two_fields(duplicate, q, a, x, b, y, rest, apart):
  match duplicate:
    case True{}: {==}
    case False{}:
      distinct_bindings_commute(Nat.is_eq(q, a), Nat.is_eq(q, b), x, y, L.lookup(q, rest), apart)

law one_swap:
  for +index: Nat
  for +q: Nat
  for +fields: L.Value
  {L.lookup(q, L.transpose(index, fields)) == L.lookup(q, fields) : L.Lookup}

def one_swap(index, q, fields):
  match index fields:
    case 0n L.Field{a, x, L.Field{b, y, rest}}:
      two_fields(Nat.is_eq(a, b), q, a, x, b, y, rest, simultaneous_hits_require_a_duplicate(q, a, b))
    case 1n+i L.Field{k, v, rest}:
      Equal.cong(L.Lookup, L.Lookup, next => L.choose(Nat.is_eq(q, k), v, next),
        L.lookup(q, L.transpose(i, rest)), L.lookup(q, rest), one_swap(i, q, rest))
    case 0n L.Field{_, _, L.Scalar{_}}: {==}
    case 0n L.Field{_, _, L.Tagged{_, _}}: {==}
    case 0n L.Field{_, _, L.Target{_, _}}: {==}
    case 0n L.Field{_, _, L.Promise{_, _}}: {==}
    case 0n L.Field{_, _, L.Failure{_}}: {==}
    case 0n L.Field{_, _, L.End{}}: {==}
    case 0n L.Field{_, _, L.More{_, _}}: {==}
    case 0n L.Field{_, _, L.Empty{}}: {==}
    case 0n L.Field{_, _, L.Pending{}}: {==}
    case 0n L.Field{_, _, L.Fulfilled{_}}: {==}
    case 0n L.Field{_, _, L.Rejected{_}}: {==}
    case 0n L.Scalar{_}: {==}
    case 0n L.Tagged{_, _}: {==}
    case 0n L.Target{_, _}: {==}
    case 0n L.Promise{_, _}: {==}
    case 0n L.Failure{_}: {==}
    case 0n L.End{}: {==}
    case 0n L.More{_, _}: {==}
    case 0n L.Empty{}: {==}
    case 0n L.Pending{}: {==}
    case 0n L.Fulfilled{_}: {==}
    case 0n L.Rejected{_}: {==}
    case 1n+_ L.Scalar{_}: {==}
    case 1n+_ L.Tagged{_, _}: {==}
    case 1n+_ L.Target{_, _}: {==}
    case 1n+_ L.Promise{_, _}: {==}
    case 1n+_ L.Failure{_}: {==}
    case 1n+_ L.End{}: {==}
    case 1n+_ L.More{_, _}: {==}
    case 1n+_ L.Empty{}: {==}
    case 1n+_ L.Pending{}: {==}
    case 1n+_ L.Fulfilled{_}: {==}
    case 1n+_ L.Rejected{_}: {==}

def L.every_permutation_preserves_every_field(steps, query, fields):
  match steps:
    case Nil{}: {==}
    case index <> rest:
      Equal.trans(L.Lookup,
        L.lookup(query, L.reorder(rest, L.transpose(index, fields))),
        L.lookup(query, L.transpose(index, fields)), L.lookup(query, fields),
        L.every_permutation_preserves_every_field(rest, query, L.transpose(index, fields)),
        one_swap(index, query, fields))

def L.every_atom_survives_with_its_original_type_and_contents(atom, path):
  match path:
    case Nil{}: {==}
    case _ <> rest: L.every_atom_survives_with_its_original_type_and_contents(atom, rest)

def L.equal_passed_atoms_have_the_same_original_constructor_and_payload(a, b, left, right, same):
  Equal.cong(L.Value, L.Atom, v => L.atom_of(v), L.Scalar{a}, L.Scalar{b},
    Equal.trans(L.Value, L.Scalar{a}, L.travel(left, L.Scalar{a}), L.Scalar{b},
      Equal.sym(L.Value, L.travel(left, L.Scalar{a}), L.Scalar{a},
        L.every_atom_survives_with_its_original_type_and_contents(a, left)),
      Equal.trans(L.Value, L.travel(left, L.Scalar{a}), L.travel(right, L.Scalar{b}), L.Scalar{b},
        same, L.every_atom_survives_with_its_original_type_and_contents(b, right))))

def L.inserting_a_missing_key_preserves_the_original_members(name, item, fields, missing):
  Equal.cong(L.Lookup, L.Insert, found => L.insert_if_missing(found, name, item, fields),
    L.lookup(name, fields), L.Missing{}, missing)

def reflexive(key: Nat) -> {Nat.is_eq(key, key) == True{} : Bool}:
  match key:
    case 0n: {==}
    case 1n+k: reflexive(k)

def L.a_present_key_cannot_be_inserted_twice_even_after_reordering(steps, name, value, new, fields):
  +ordered = L.reorder(steps, L.Field{name, value, fields})
  Equal.cong(L.Lookup, L.Insert, found => L.insert_if_missing(found, name, new, ordered),
    L.lookup(name, ordered), L.Present{value},
    Equal.trans(L.Lookup, L.lookup(name, ordered), L.lookup(name, L.Field{name, value, fields}), L.Present{value},
      L.every_permutation_preserves_every_field(steps, name, L.Field{name, value, fields}),
      Equal.cong(Bool, L.Lookup, hit => L.choose(hit, value, L.lookup(name, fields)),
        Nat.is_eq(name, name), True{}, reflexive(name))))

def L.passage_and_reordering_preserve_every_observed_member(path, steps, key, fields):
  Equal.trans(L.Lookup, L.lookup(key, L.reorder(steps, L.observe(L.travel(path, fields)))),
    L.lookup(key, L.observe(L.travel(path, fields))), L.lookup(key, L.observe(fields)),
    L.every_permutation_preserves_every_field(steps, key, L.observe(L.travel(path, fields))),
    Equal.cong(L.Value, L.Lookup, x => L.lookup(key, x),
      L.observe(L.travel(path, fields)), L.observe(fields),
      L.observations_survive_any_finite_route(path, fields)))

def L.settlement_observations_preserve_the_outcome_and_not_the_handle(handle, value, reason, details): {==}

def L.a_tag_keeps_one_payload_and_a_target_keeps_its_home(path, tag, payload, home, route):
  L.observations_survive_any_finite_route(path,
    L.Tagged{tag, L.More{payload, L.More{L.Target{home, route}, L.End{}}}})

def storage_retains(fits: Bool, +atom: L.Atom) -> {L.read_integer(L.store(fits, atom)) == atom : L.Atom}:
  match fits:
    case False{}: {==}
    case True{}: {==}

def L.either_integer_representation_retains_the_same_arithmetic_value(limit, sign, rank):
  storage_retains(Nat.is_lt(rank, limit), L.integer(sign, rank))

def extremes(+limit: Nat, +value: L.Atom) -> {
  [L.store(Nat.is_lt(limit, 1n+limit), value), L.store(Nat.is_lt(limit, limit), value)] ==
  [L.Small{value}, L.Large{value}] : List<&2, L.IntegerStorage>}:
  match limit:
    case 0n: {==}
    case 1n+k: extremes(k, value)

def L.both_sides_of_the_signed_range_switch_at_the_same_rank(limit, sign):
  extremes(limit, L.integer(sign, limit))

def L.the_two_integer_signs_preserve_their_respective_ranks(rank): {==}

law send_choice:
  for +hit: Bool
  for +item: L.Value
  for +fallback: L.Lookup
  for +peer: Nat
  {L.choose(hit, L.send(item, peer), L.send_member(fallback, peer)) ==
   L.send_member(L.choose(hit, item, fallback), peer) : L.Lookup}

def send_choice(hit, item, fallback, peer):
  match hit:
    case True{}: {==}
    case False{}: {==}

law send_preserves_lookup:
  for +fields: L.Value
  for +name: Nat
  for +peer: Nat
  {L.lookup(name, L.send(fields, peer)) == L.send_member(L.lookup(name, fields), peer) : L.Lookup}

def send_preserves_lookup(fields, name, peer):
  match fields:
    case L.Field{key, item, rest}:
      +hit = Nat.is_eq(name, key)
      +fallback = L.lookup(name, rest)
      Equal.trans(L.Lookup, L.choose(hit, L.send(item, peer), L.lookup(name, L.send(rest, peer))),
        L.choose(hit, L.send(item, peer), L.send_member(fallback, peer)),
        L.send_member(L.choose(hit, item, fallback), peer),
        Equal.cong(L.Lookup, L.Lookup, row => L.choose(hit, L.send(item, peer), row),
          L.lookup(name, L.send(rest, peer)), L.send_member(fallback, peer),
          send_preserves_lookup(rest, name, peer)),
        send_choice(hit, item, fallback, peer))
    case L.Scalar{_}: {==}
    case L.Tagged{_, _}: {==}
    case L.Target{_, _}: {==}
    case L.Promise{_, _}: {==}
    case L.Failure{_}: {==}
    case L.End{}: {==}
    case L.More{_, _}: {==}
    case L.Empty{}: {==}
    case L.Pending{}: {==}
    case L.Fulfilled{_}: {==}
    case L.Rejected{_}: {==}

def L.every_hop_may_reorder_fields_without_changing_any_routed_member(hops, name, fields):
  match hops:
    case Nil{}: {==}
    case L.Hop{peer, steps} <> rest:
      +sent = L.send(fields, peer)
      +next = L.reorder(steps, sent)
      +one = L.send_member(L.lookup(name, fields), peer)
      Equal.trans(L.Lookup, L.lookup(name, L.forward(rest, next)),
        L.carry(rest, L.lookup(name, next)), L.carry(rest, one),
        L.every_hop_may_reorder_fields_without_changing_any_routed_member(rest, name, next),
        Equal.cong(L.Lookup, L.Lookup, member => L.carry(rest, member), L.lookup(name, next), one,
          Equal.trans(L.Lookup, L.lookup(name, next), L.lookup(name, sent), one,
            L.every_permutation_preserves_every_field(steps, name, sent),
            send_preserves_lookup(fields, name, peer))))

def L.an_exchange_reaches_the_requested_position(prefix, a, b, x, y, rest, different):
  match prefix:
    case Nil{}:
      Equal.cong(Bool, L.Value, same => L.exchange(same, a, x, b, y, rest),
        Nat.is_eq(a, b), False{}, different)
    case L.Binding{name, item} <> tail:
      Equal.cong(L.Value, L.Value, suffix => L.Field{name, item, suffix},
        L.transpose(L.offset(tail), L.prepend(tail, L.Field{a, x, L.Field{b, y, rest}})),
        L.prepend(tail, L.Field{b, y, L.Field{a, x, rest}}),
        L.an_exchange_reaches_the_requested_position(tail, a, b, x, y, rest, different))
