import Base
import ./order.bend as Order
import ../leaf_laws/LAWS.bend as Leaf
import ../leaf_laws/PROOF.bend as LeafProof
import ./LAWS.bend as L

def L.a_flat_stream_tracks_the_tree_in_every_context(values, state, tail):
  match values:
    case L.NoMore{}: {==}
    case L.AtomThen{rest}: L.a_flat_stream_tracks_the_tree_in_every_context(rest, L.complete(state), tail)
    case L.GroupThen{g, body, rest}:
      +inside = L.begin(state, g)
      +outside = L.end(g, L.visit(body, inside))
      +after = L.flatten(rest, tail)
      Equal.trans(L.State, L.scan(L.flatten(body, L.Closer{g} <> after), inside),
        L.scan(after, outside), L.scan(tail, L.visit(rest, outside)),
        L.a_flat_stream_tracks_the_tree_in_every_context(body, inside, L.Closer{g} <> after),
        L.a_flat_stream_tracks_the_tree_in_every_context(rest, outside, tail))

def L.each_empty_group_contributes_one_value(state, g):
  match state g:
    case L.Malformed{} L.Braces{}: {==}
    case L.Malformed{} L.Angles{}: {==}
    case L.Malformed{} L.Brackets{}: {==}
    case L.Finished{} L.Brackets{}: {==}
    case L.Finished{} L.Braces{}: {==}
    case L.Finished{} L.Angles{}: {==}
    case L.Outside{} L.Brackets{}: {==}
    case L.Outside{} L.Braces{}: {==}
    case L.Outside{} L.Angles{}: {==}
    case L.WantKey{_} L.Brackets{}: {==}
    case L.WantKey{_} L.Braces{}: {==}
    case L.WantKey{_} L.Angles{}: {==}
    case L.WantValue{_} L.Brackets{}: {==}
    case L.WantValue{_} L.Braces{}: {==}
    case L.WantValue{_} L.Angles{}: {==}
    case L.Items{_} L.Brackets{}: {==}
    case L.Items{_} L.Braces{}: {==}
    case L.Items{_} L.Angles{}: {==}
    case L.Fields{_} L.Brackets{}: {==}
    case L.Fields{_} L.Braces{}: {==}
    case L.Fields{_} L.Angles{}: {==}

def L.list_and_record_take_one_child_at_a_time(state): {==}

def L.structs_alternate_keys_and_values(state): {==}

def L.a_dangling_key_cannot_close(state, g):
  match g:
    case L.Brackets{}: {==}
    case L.Braces{}: {==}
    case L.Angles{}: {==}

def L.a_closer_must_match_the_innermost_group(state): {==}

def L.a_stray_closer_is_rejected(g):
  match g:
    case L.Brackets{}: {==}
    case L.Braces{}: {==}
    case L.Angles{}: {==}

def L.arbitrary_between_token_whitespace_preserves_the_scan(tokens, state):
  match tokens:
    case Nil{}: {==}
    case L.Between{_} <> rest: L.arbitrary_between_token_whitespace_preserves_the_scan(rest, state)
    case L.Atomic{} <> rest: L.arbitrary_between_token_whitespace_preserves_the_scan(rest, L.complete(state))
    case L.Opener{g} <> rest: L.arbitrary_between_token_whitespace_preserves_the_scan(rest, L.begin(state, g))
    case L.Closer{g} <> rest: L.arbitrary_between_token_whitespace_preserves_the_scan(rest, L.end(g, state))

def L.a_malformed_prefix_cannot_be_repaired(suffix):
  match suffix:
    case Nil{}: {==}
    case L.Atomic{} <> rest: L.a_malformed_prefix_cannot_be_repaired(rest)
    case L.Between{_} <> rest: L.a_malformed_prefix_cannot_be_repaired(rest)
    case L.Opener{g} <> rest:
      match g:
        case L.Brackets{}: L.a_malformed_prefix_cannot_be_repaired(rest)
        case L.Angles{}: L.a_malformed_prefix_cannot_be_repaired(rest)
        case L.Braces{}: L.a_malformed_prefix_cannot_be_repaired(rest)
    case L.Closer{g} <> rest:
      match g:
        case L.Brackets{}: L.a_malformed_prefix_cannot_be_repaired(rest)
        case L.Angles{}: L.a_malformed_prefix_cannot_be_repaired(rest)
        case L.Braces{}: L.a_malformed_prefix_cannot_be_repaired(rest)

def L.an_atom_completes_one_document(suffix):
  match suffix:
    case Nil{}: {==}
    case L.Between{_} <> rest: L.an_atom_completes_one_document(rest)
    case L.Atomic{} <> rest: L.a_malformed_prefix_cannot_be_repaired(rest)
    case L.Opener{group} <> rest:
      match group:
        case L.Braces{}: L.a_malformed_prefix_cannot_be_repaired(rest)
        case L.Brackets{}: L.a_malformed_prefix_cannot_be_repaired(rest)
        case L.Angles{}: L.a_malformed_prefix_cannot_be_repaired(rest)
    case L.Closer{group} <> rest:
      match group:
        case L.Braces{}: L.a_malformed_prefix_cannot_be_repaired(rest)
        case L.Brackets{}: L.a_malformed_prefix_cannot_be_repaired(rest)
        case L.Angles{}: L.a_malformed_prefix_cannot_be_repaired(rest)

law resume_scan:
  for +prefix: List<&2, L.Token>
  for +suffix: List<&2, L.Token>
  for +state: L.State
  {L.scan(List.append(&2, L.Token, prefix, suffix), state) == L.scan(suffix, L.scan(prefix, state)) : L.State}

def resume_scan(prefix, suffix, state):
  match prefix:
    case Nil{}: {==}
    case L.Atomic{} <> rest: resume_scan(rest, suffix, L.complete(state))
    case L.Between{_} <> rest: resume_scan(rest, suffix, state)
    case L.Opener{group} <> rest: resume_scan(rest, suffix, L.begin(state, group))
    case L.Closer{group} <> rest: resume_scan(rest, suffix, L.end(group, state))

def L.only_gaps_can_follow_any_finished_value(prefix, suffix, accepted):
  Equal.trans(L.State, L.scan(List.append(&2, L.Token, prefix, suffix), L.Outside{}),
    L.scan(suffix, L.scan(prefix, L.Outside{})), L.finish(L.compact(suffix)),
    resume_scan(prefix, suffix, L.Outside{}),
    Equal.trans(L.State, L.scan(suffix, L.scan(prefix, L.Outside{})),
      L.scan(suffix, L.Finished{}), L.finish(L.compact(suffix)),
      Equal.cong(L.State, L.State, state => L.scan(suffix, state),
        L.scan(prefix, L.Outside{}), L.Finished{}, accepted),
      L.an_atom_completes_one_document(suffix)))

def L.four_ascii_gaps(): {==}

def L.delimiter_assignments(): {==}

def L.only_four_ascii_bytes_are_ignored(byte, s, t, c, l):
  %Equal.sym(Bool, Nat.is_eq(byte, 32n), False{}, s) : {L.classify(_, Nat.is_eq(byte, 9n), Nat.is_eq(byte, 13n), Nat.is_eq(byte, 10n), byte) ==
    L.Significant{byte} : L.Boundary}
  %Equal.sym(Bool, Nat.is_eq(byte, 9n), False{}, t) : {L.classify(False{}, _, Nat.is_eq(byte, 13n), Nat.is_eq(byte, 10n), byte) ==
    L.Significant{byte} : L.Boundary}
  %Equal.sym(Bool, Nat.is_eq(byte, 13n), False{}, c) : {L.classify(False{}, False{}, _, Nat.is_eq(byte, 10n), byte) ==
    L.Significant{byte} : L.Boundary}
  %Equal.sym(Bool, Nat.is_eq(byte, 10n), False{}, l) : {L.classify(False{}, False{}, False{}, _, byte) == L.Significant{byte} : L.Boundary}
  {==}

def L.empty_and_zero_prefixed_headers_are_refused(ascii, digit, tail): {==}

def L.concrete_sign_and_leaf_markers(tail): {==}

def L.only_textual_payloads_need_utf8(utf8, negative): {==}

def L.boolean_tags_do_not_consume_a_body(suffix): {==}

def L.a_double_consumes_exactly_eight_bytes(a, b, c, d, e, f, g, h, suffix): {==}

def L.a_short_double_is_incomplete(bytes, missing_minus_one, short):
  +width = Nat.add(Leaf.width(bytes), 1n+missing_minus_one)
  Equal.cong(Leaf.LeafRead, L.Primitive, body => L.DoubleBody{body},
    Leaf.read_body(8n, bytes, Leaf.BinaryLeaf{}), Leaf.TruncatedLeaf{},
    Equal.trans(Leaf.LeafRead,
      Leaf.read_body(8n, bytes, Leaf.BinaryLeaf{}),
      Leaf.read_body(width, bytes, Leaf.BinaryLeaf{}), Leaf.TruncatedLeaf{},
      Equal.cong(Nat, Leaf.LeafRead, n => Leaf.read_body(n, bytes, Leaf.BinaryLeaf{}),
        8n, width, Equal.sym(Nat, width, 8n, short)),
      Leaf.insufficient_bytes_are_refused(Leaf.BinaryLeaf{}, bytes, missing_minus_one)))

def L.bare_names_keep_their_bytes_and_expand_by_position(first, tail): {==}

def L.a_midpoint_chooses_the_even_significand(a, b, distance):
  match distance:
    case 0n: {==}
    case 1n+d: L.a_midpoint_chooses_the_even_significand(a, b, d)

def L.a_strictly_closer_neighbor_wins_regardless_of_parity(a, b, distance, gap, parity):
  match distance parity:
    case 0n True{}: {==}
    case 0n False{}: {==}
    case 1n+d True{}: L.a_strictly_closer_neighbor_wins_regardless_of_parity(a, b, d, gap, True{})
    case 1n+d False{}: L.a_strictly_closer_neighbor_wins_regardless_of_parity(a, b, d, gap, False{})
