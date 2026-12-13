import Base
import ../leaf_laws/LAWS.bend as Leaf

# Pinned Notation.md, concrete grammar. The scanner sees complete atoms,
# including counted payloads. Inside those payloads even delimiters and
# ASCII whitespace are data. See leaf_laws for the exact byte boundary.
type Group is Data:
  Brackets{}
  Braces{}
  Angles{}

type Gap is Data:
  SP{}
  HT{}
  CR{}
  LF{}

type Token is Data:
  Atomic{}
  Opener{group: Group}
  Closer{group: Group}
  Between{space: Gap}

# Each open group remembers the state to resume when its value is complete.
# The generic grammar permits any value as a key or record head.
type State is Data:
  Outside{}
  Finished{}
  Items{outer: State}
  Fields{outer: State}
  WantKey{outer: State}
  WantValue{outer: State}
  Malformed{}

def complete(+state: State) -> State:
  match state:
    case Outside{}: Finished{}
    case Finished{}: Malformed{}
    case WantKey{outer}: WantValue{outer}
    case WantValue{outer}: WantKey{outer}
    case _: state

def begin(+state: State, group: Group) -> State:
  match state group:
    case Malformed{} _: Malformed{}
    case Finished{} _: Malformed{}
    case _ Brackets{}: Items{state}
    case _ Braces{}: WantKey{state}
    case _ Angles{}: Fields{state}

def end(group: Group, state: State) -> State:
  match group state:
    case Brackets{} Items{outer}: complete(outer)
    case Braces{} WantKey{outer}: complete(outer)
    case Angles{} Fields{outer}: complete(outer)
    case _ _: Malformed{}

def scan(tokens: List<&2, Token>, state: State) -> State:
  match tokens:
    case Nil{}: state
    case Atomic{} <> rest: scan(rest, complete(state))
    case Opener{group} <> rest: scan(rest, begin(state, group))
    case Closer{group} <> rest: scan(rest, end(group, state))
    case Between{_} <> rest: scan(rest, state)

# A forest is a sequence of values with matching delimiters. Even an
# unpaired struct child can be represented so that refusal is observable.
type Forest is Data:
  NoMore{}
  AtomThen{rest: Forest}
  GroupThen{group: Group, children: Forest, rest: Forest}

def flatten(values: Forest, tail: List<&2, Token>) -> List<&2, Token>:
  match values:
    case NoMore{}: tail
    case AtomThen{rest}: Atomic{} <> flatten(rest, tail)
    case GroupThen{+g, body, rest}: Opener{g} <> flatten(body, Closer{g} <> flatten(rest, tail))

def visit(values: Forest, state: State) -> State:
  match values:
    case NoMore{}: state
    case AtomThen{rest}: visit(rest, complete(state))
    case GroupThen{+g, body, rest}: visit(rest, end(g, visit(body, begin(state, g))))

law a_flat_stream_tracks_the_tree_in_every_context:
  for +values: Forest
  for +state: State
  for +tail: List<&2, Token>
  {scan(flatten(values, tail), state) == scan(tail, visit(values, state)) : State}

law each_empty_group_contributes_one_value:
  for +state: State
  for +g: Group
  {scan([Opener{g}, Closer{g}], state) == complete(state) : State}

law list_and_record_take_one_child_at_a_time:
  for +state: State
  {[complete(Items{state}), complete(Fields{state})] == [Items{state}, Fields{state}] : List<&2, State>}

law structs_alternate_keys_and_values:
  for +state: State
  {[complete(WantKey{state}), complete(WantValue{state})] ==
    [WantValue{state}, WantKey{state}] : List<&2, State>}

law a_dangling_key_cannot_close:
  for +state: State
  for +g: Group
  {end(g, WantValue{state}) == Malformed{} : State}

law a_closer_must_match_the_innermost_group:
  for +state: State
  {[end(Angles{}, Items{state}), end(Braces{}, Items{state}),
    end(Angles{}, WantKey{state}), end(Brackets{}, WantKey{state}),
    end(Braces{}, Fields{state}), end(Brackets{}, Fields{state})] ==
    [Malformed{}, Malformed{}, Malformed{}, Malformed{}, Malformed{}, Malformed{}] : List<&2, State>}

law a_stray_closer_is_rejected:
  for +g: Group
  {end(g, Outside{}) == Malformed{} : State}

# Gaps may appear at every boundary, including in malformed input.
def compact(tokens: List<&2, Token>) -> List<&2, Token>:
  match tokens:
    case Nil{}: Nil{}
    case Between{_} <> rest: compact(rest)
    case token <> rest: token <> compact(rest)

law arbitrary_between_token_whitespace_preserves_the_scan:
  for +tokens: List<&2, Token>
  for +state: State
  {scan(compact(tokens), state) == scan(tokens, state) : State}

# The framed input contains exactly one concrete value. A finished value
# and an empty document are distinct, even with arbitrary gaps. A second
# root cannot become part of the first by adding any number of groups.
def finish(suffix: List<&2, Token>) -> State:
  match suffix:
    case Nil{}: Finished{}
    case _ <> _: Malformed{}

law an_atom_completes_one_document:
  for +suffix: List<&2, Token>
  {scan(Atomic{} <> suffix, Outside{}) == finish(compact(suffix)) : State}

law only_gaps_can_follow_any_finished_value:
  for +prefix: List<&2, Token>
  for +suffix: List<&2, Token>
  for accepted: {scan(prefix, Outside{}) == Finished{} : State}
  {scan(List.append(&2, Token, prefix, suffix), Outside{}) == finish(compact(suffix)) : State}

# Concrete ASCII punctuation. None of these tests applies inside an atom.
type Delimiter is Data:
  Punctuation{token: Token}
  NotPunctuation{}

def delimiter(ascii: Nat) -> Delimiter:
  match ascii:
    case 91n: Punctuation{Opener{Brackets{}}}
    case 93n: Punctuation{Closer{Brackets{}}}
    case 123n: Punctuation{Opener{Braces{}}}
    case 125n: Punctuation{Closer{Braces{}}}
    case 60n: Punctuation{Opener{Angles{}}}
    case 62n: Punctuation{Closer{Angles{}}}
    case _: NotPunctuation{}

type Boundary is Data:
  SkipGap{gap: Gap}
  Significant{byte: Nat}

def classify(sp: Bool, ht: Bool, cr: Bool, lf: Bool, other: Nat) -> Boundary:
  match sp ht cr lf:
    case True{} _ _ _: SkipGap{SP{}}
    case _ True{} _ _: SkipGap{HT{}}
    case _ _ True{} _: SkipGap{CR{}}
    case _ _ _ True{}: SkipGap{LF{}}
    case _ _ _ _: Significant{other}

def boundary(+ascii: Nat) -> Boundary:
  classify(Nat.is_eq(ascii, 32n), Nat.is_eq(ascii, 9n), Nat.is_eq(ascii, 13n),
    Nat.is_eq(ascii, 10n), ascii)

law only_four_ascii_bytes_are_ignored:
  for +byte: Nat
  for s: {Nat.is_eq(byte, 32n) == False{} : Bool}
  for t: {Nat.is_eq(byte, 9n) == False{} : Bool}
  for c: {Nat.is_eq(byte, 13n) == False{} : Bool}
  for l: {Nat.is_eq(byte, 10n) == False{} : Bool}
  {boundary(byte) == Significant{byte} : Boundary}

law four_ascii_gaps:
  {[boundary(32n), boundary(9n), boundary(13n), boundary(10n)] ==
    [SkipGap{SP{}}, SkipGap{HT{}}, SkipGap{CR{}}, SkipGap{LF{}}] : List<&2, Boundary>}

law delimiter_assignments:
  {[delimiter(91n), delimiter(93n), delimiter(123n), delimiter(125n), delimiter(60n), delimiter(62n)] ==
   [Punctuation{Opener{Brackets{}}}, Punctuation{Closer{Brackets{}}},
    Punctuation{Opener{Braces{}}}, Punctuation{Closer{Braces{}}},
    Punctuation{Opener{Angles{}}}, Punctuation{Closer{Angles{}}}] : List<&2, Delimiter>}

law a_malformed_prefix_cannot_be_repaired:
  for +suffix: List<&2, Token>
  {scan(suffix, Malformed{}) == Malformed{} : State}

# Terminals are ASCII byte values. Decimal digits have already been lexed.
# Header classification depends on the trailing marker, never on the
# magnitude, so a negative zero spelling is a syntactic integer too.
type Digit is Data:
  ZeroDigit{}
  NonzeroDigit{}

type Header is Data:
  IntegerHeader{negative: Bool}
  StringHeader{}
  SymbolHeader{}
  BytesHeader{}
  BadHeader{}

def marker(ascii: Nat) -> Header:
  match ascii:
    case 43n: IntegerHeader{False{}}
    case 45n: IntegerHeader{True{}}
    case 34n: StringHeader{}
    case 39n: SymbolHeader{}
    case 58n: BytesHeader{}
    case _: BadHeader{}

def header(digits: List<&2, Digit>, ascii: Nat) -> Header:
  match digits:
    case Nil{}: BadHeader{}
    case ZeroDigit{} <> _ <> _: BadHeader{}
    case _: marker(ascii)

law empty_and_zero_prefixed_headers_are_refused:
  for +ascii: Nat
  for +digit: Digit
  for +tail: List<&2, Digit>
  {[header(Nil{}, ascii), header(ZeroDigit{} <> digit <> tail, ascii)] ==
    [BadHeader{}, BadHeader{}] : List<&2, Header>}

def terminals(+digits: List<&2, Digit>) -> List<&2, Header>:
  [header(digits, 43n), header(digits, 45n), header(digits, 34n), header(digits, 39n), header(digits, 58n)]

law concrete_sign_and_leaf_markers:
  for +tail: List<&2, Digit>
  {[terminals([ZeroDigit{}]), terminals(NonzeroDigit{} <> tail)] ==
   [[IntegerHeader{False{}}, IntegerHeader{True{}}, StringHeader{}, SymbolHeader{}, BytesHeader{}],
    [IntegerHeader{False{}}, IntegerHeader{True{}}, StringHeader{}, SymbolHeader{}, BytesHeader{}]] :
    List<&2, List<&2, Header>>}

# The UTF-8 validator is an input. A payload with an overlong encoding,
# a surrogate, or a non-scalar code point must fail that validator.
def accepts_body(tag: Header, utf8: Bool) -> Bool:
  match tag:
    case StringHeader{}: utf8
    case SymbolHeader{}: utf8
    case BytesHeader{}: True{}
    case _: False{}

law only_textual_payloads_need_utf8:
  for +utf8: Bool
  for +negative: Bool
  {[accepts_body(StringHeader{}, utf8), accepts_body(SymbolHeader{}, utf8),
    accepts_body(BytesHeader{}, utf8), accepts_body(IntegerHeader{negative}, utf8),
    accepts_body(BadHeader{}, utf8)] ==
    [utf8, utf8, True{}, False{}, False{}] : List<&2, Bool>}

# Binary64 is opaque here. An abstract decimal has already been rounded
# to nearest with ties to even. The Float64 book compares the IEEE fields.
type Primitive is Data:
  Truth{value: Bool, suffix: List<&2, Nat>}
  DoubleBody{read: Leaf.LeafRead}
  UnknownPrimitive{}

def primitive(ascii: Nat, bytes: List<&2, Nat>) -> Primitive:
  match ascii:
    case 116n: Truth{True{}, bytes}
    case 102n: Truth{False{}, bytes}
    case 68n: DoubleBody{Leaf.read_body(8n, bytes, Leaf.BinaryLeaf{})}
    case _: UnknownPrimitive{}

law boolean_tags_do_not_consume_a_body:
  for +suffix: List<&2, Nat>
  {[primitive(116n, suffix), primitive(102n, suffix)] ==
    [Truth{True{}, suffix}, Truth{False{}, suffix}] : List<&2, Primitive>}

law a_double_consumes_exactly_eight_bytes:
  for +a: Nat
  for +b: Nat
  for +c: Nat
  for +d: Nat
  for +e: Nat
  for +f: Nat
  for +g: Nat
  for +h: Nat
  for +suffix: List<&2, Nat>
  {primitive(68n, a <> b <> c <> d <> e <> f <> g <> h <> suffix) ==
   DoubleBody{Leaf.LeafBody{Leaf.BinaryLeaf{}, [a, b, c, d, e, f, g, h], suffix}} : Primitive}

law a_short_double_is_incomplete:
  for +bytes: List<&2, Nat>
  for +missing_minus_one: Nat
  for short: {Nat.add(Leaf.width(bytes), 1n+missing_minus_one) == 8n : Nat}
  {primitive(68n, bytes) == DoubleBody{Leaf.TruncatedLeaf{}} : Primitive}

# In the human-readable grammar an unquoted name expands differently
# as a struct key and as a record head. Name syntax is assumed validated.
type NamePlace is Data:
  StructKey{}
  RecordHead{}

def expand(place: NamePlace, name: List<&2, Nat>) -> Leaf.LeafRead:
  match place:
    case StructKey{}: Leaf.LeafBody{Leaf.StringLeaf{}, name, Nil{}}
    case RecordHead{}: Leaf.LeafBody{Leaf.SymbolLeaf{}, name, Nil{}}

law bare_names_keep_their_bytes_and_expand_by_position:
  for +first: Nat
  for +tail: List<&2, Nat>
  {[expand(StructKey{}, first <> tail), expand(RecordHead{}, first <> tail)] ==
    [Leaf.LeafBody{Leaf.StringLeaf{}, first <> tail, Nil{}},
     Leaf.LeafBody{Leaf.SymbolLeaf{}, first <> tail, Nil{}}] : List<&2, Leaf.LeafRead>}

# Decimal conversion supplies adjacent finite binary64 candidates with
# opposite significand parity and exact distances in common units. The
# model decides rounding after those distances have been computed.
def nearest(a: Nat, b: Nat, da: Nat, db: Nat, a_even: Bool) -> Nat:
  match da db a_even:
    case 0n 0n True{}: a
    case 0n 0n False{}: b
    case 0n 1n+_ _: a
    case 1n+_ 0n _: b
    case 1n+x 1n+y parity: nearest(a, b, x, y, parity)

law a_midpoint_chooses_the_even_significand:
  for +a: Nat
  for +b: Nat
  for +distance: Nat
  {[nearest(a, b, distance, distance, True{}), nearest(a, b, distance, distance, False{})] ==
    [a, b] : List<&2, Nat>}

law a_strictly_closer_neighbor_wins_regardless_of_parity:
  for +a: Nat
  for +b: Nat
  for +distance: Nat
  for +gap: Nat
  for +parity: Bool
  {[nearest(a, b, distance, Nat.add(distance, 1n+gap), parity),
    nearest(a, b, Nat.add(distance, 1n+gap), distance, parity)] == [a, b] : List<&2, Nat>}
