import Base

# Syrup draft, Sorting Algorithm, and ADR-0001. Notation.md permits
# arbitrary field order. The codec compares complete encoded string keys
# independently of their values, and complete encoded set elements.
# Naturals cover every octet without requiring a machine word bound.
def compare_byte(a: Nat, b: Nat, later: Bool) -> Bool:
  match a b:
    case 0n 0n: later
    case 0n 1n+_: True{}
    case 1n+_ 0n: False{}
    case 1n+x 1n+y: compare_byte(x, y, later)

def before(a: List<&2, Nat>, b: List<&2, Nat>) -> Bool:
  match a b:
    case _ Nil{}: False{}
    case Nil{} _ <> _: True{}
    case x <> xs y <> ys: compare_byte(x, y, before(xs, ys))

# The decoder carries only the previous span. The reference specification
# compares each span to every later one, including non-adjacent duplicates.
def scan(spans: List<&2, List<&2, Nat>>, +previous: List<&2, Nat>) -> Bool:
  match spans:
    case Nil{}: True{}
    case +next <> tail: Bool.and(before(previous, next), scan(tail, next))

def below(+a: List<&2, Nat>, spans: List<&2, List<&2, Nat>>) -> Bool:
  match spans:
    case Nil{}: True{}
    case next <> tail: Bool.and(before(a, next), below(a, tail))

def pairwise(spans: List<&2, List<&2, Nat>>) -> Bool:
  match spans:
    case Nil{}: True{}
    case first <> +tail: Bool.and(below(first, tail), pairwise(tail))

law adjacent_scan_agrees_with_all_pairs:
  for +rest: List<&2, List<&2, Nat>>
  for +first: List<&2, Nat>
  {scan(rest, first) == pairwise(first <> rest) : Bool}

law a_common_prefix_cannot_change_the_decision:
  for +prefix: List<&2, Nat>
  for +a: List<&2, Nat>
  for +b: List<&2, Nat>
  {before(List.append(&2, Nat, prefix, a), List.append(&2, Nat, prefix, b)) == before(a, b) : Bool}

law the_first_different_octet_decides_in_both_directions:
  for +lower: Nat
  for +extra: Nat
  for +a: List<&2, Nat>
  for +b: List<&2, Nat>
  {[scan([Nat.add(lower, 1n+extra) <> b], lower <> a),
    scan([lower <> a], Nat.add(lower, 1n+extra) <> b)] == [True{}, False{}] : List<&2, Bool>}

law a_duplicate_cannot_be_followed_by_a_repair:
  for +span: List<&2, Nat>
  for +rest: List<&2, List<&2, Nat>>
  {scan(span <> rest, span) == False{} : Bool}

law a_proper_prefix_sorts_first:
  for +short: List<&2, Nat>
  for +byte: Nat
  for +rest: List<&2, Nat>
  {before(short, List.append(&2, Nat, short, byte <> rest)) == True{} : Bool}

def same_byte(+x: Nat, +rest: Bool) -> {compare_byte(x, x, rest) == rest : Bool}:
  match x:
    case 0n: {==}
    case 1n+y: same_byte(y, rest)

def a_common_prefix_cannot_change_the_decision(prefix, a, b):
  match prefix:
    case Nil{}: {==}
    case x <> xs:
      +rest = before(List.append(&2, Nat, xs, a), List.append(&2, Nat, xs, b))
      Equal.trans(Bool, compare_byte(x, x, rest), rest, before(a, b), same_byte(x, rest),
        a_common_prefix_cannot_change_the_decision(xs, a, b))

def the_first_different_octet_decides_in_both_directions(lower, extra, a, b):
  match lower:
    case 0n: {==}
    case 1n+x: the_first_different_octet_decides_in_both_directions(x, extra, a, b)

def strict(+span: List<&2, Nat>) -> {before(span, span) == False{} : Bool}:
  match span:
    case Nil{}: {==}
    case x <> xs:
      Equal.trans(Bool, compare_byte(x, x, before(xs, xs)), before(xs, xs), False{},
        same_byte(x, before(xs, xs)), strict(xs))

def a_duplicate_cannot_be_followed_by_a_repair(span, rest):
  %strict(span) : {Bool.and(before(span, span), scan(rest, span)) == Bool.and(_, scan(rest, span)) : Bool}
  {==}

def a_proper_prefix_sorts_first(short, byte, rest):
  match short:
    case Nil{}: {==}
    case x <> xs:
      +smaller = before(xs, List.append(&2, Nat, xs, byte <> rest))
      Equal.trans(Bool, compare_byte(x, x, smaller), smaller, True{}, same_byte(x, smaller),
        a_proper_prefix_sorts_first(xs, byte, rest))

# If equal leading octets pass the decision on to the suffixes, preserve
# the implication from those suffixes. Different leading octets settle it.
def impossible(+x: Bool, p: {False{} == True{} : Bool}) -> {x == True{} : Bool}:
  match x:
    case False{}: p
    case True{}: {==}

law extend:
  for +a: Nat
  for +b: Nat
  for +c: Nat
  for +ab: Bool
  for +bc: Bool
  for +ac: Bool
  for induction: ({ab == True{} : Bool}) -> ({bc == True{} : Bool}) -> {ac == True{} : Bool}
  for left: {compare_byte(a, b, ab) == True{} : Bool}
  for right: {compare_byte(b, c, bc) == True{} : Bool}
  {compare_byte(a, c, ac) == True{} : Bool}

def extend(a, b, c, ab, bc, ac, induction, left, right):
  match a b c:
    case 0n 0n 0n: induction(left, right)
    case 0n 0n 1n+_: {==}
    case 0n 1n+_ 0n: impossible(ac, right)
    case 0n 1n+_ 1n+_: {==}
    case 1n+x 0n _: impossible(compare_byte(1n+x, c, ac), left)
    case 1n+_ 1n+_ 0n: right
    case 1n+x 1n+y 1n+z: extend(x, y, z, ab, bc, ac, induction, left, right)

law transitive:
  for +a: List<&2, Nat>
  for +b: List<&2, Nat>
  for +c: List<&2, Nat>
  for left: {before(a, b) == True{} : Bool}
  for right: {before(b, c) == True{} : Bool}
  {before(a, c) == True{} : Bool}

def transitive(a, b, c, left, right):
  match a b c:
    case _ Nil{} Nil{}: right
    case _ _ <> _ Nil{}: right
    case Nil{} _ _ <> _: {==}
    case x <> xs Nil{} z <> zs: impossible(before(x <> xs, z <> zs), left)
    case x <> xs y <> ys z <> zs:
      extend(x, y, z, before(xs, ys), before(ys, zs), before(xs, zs),
        l => r => transitive(xs, ys, zs, l, r), left, right)

def first_true(+a: Bool, b: Bool, p: {Bool.and(a, b) == True{} : Bool}) -> {a == True{} : Bool}:
  match a:
    case True{}: {==}
    case False{}: p

def second_true(a: Bool, +b: Bool, p: {Bool.and(a, b) == True{} : Bool}) -> {b == True{} : Bool}:
  match a:
    case True{}: p
    case False{}: impossible(b, p)

def both(+a: Bool, +b: Bool, x: {a == True{} : Bool}, y: {b == True{} : Bool}) -> {Bool.and(a, b) == True{} : Bool}:
  match a:
    case True{}: y
    case False{}: x

law lower_bound:
  for +a: List<&2, Nat>
  for +b: List<&2, Nat>
  for +rest: List<&2, List<&2, Nat>>
  for +left: {before(a, b) == True{} : Bool}
  for +right: {below(b, rest) == True{} : Bool}
  {below(a, rest) == True{} : Bool}

def lower_bound(a, b, rest, left, right):
  match rest:
    case Nil{}: {==}
    case c <> tail:
      both(before(a, c), below(a, tail),
        transitive(a, b, c, left, first_true(before(b, c), below(b, tail), right)),
        lower_bound(a, b, tail, left, second_true(before(b, c), below(b, tail), right)))

# The oldest-to-tail comparisons follow when both nearer
# comparisons succeeded. Any failure must still reject the input.
law redundant:
  for +ab: Bool
  for +bc: Bool
  for +ac: Bool
  for +later: Bool
  for implied: ({ab == True{} : Bool}) -> ({bc == True{} : Bool}) -> {ac == True{} : Bool}
  {Bool.and(ab, Bool.and(bc, later)) == Bool.and(Bool.and(ab, ac), Bool.and(bc, later)) : Bool}

def redundant(ab, bc, ac, later, implied):
  match ab bc ac:
    case False{} _ _: {==}
    case True{} False{} False{}: {==}
    case True{} False{} True{}: {==}
    case True{} True{} c:
      %Equal.sym(Bool, c, True{}, implied({==}, {==})) : {later == Bool.and(_, later) : Bool}
      {==}

def adjacent_scan_agrees_with_all_pairs(rest, first):
  match rest:
    case Nil{}: {==}
    case b <> tail:
      +ab = before(first, b)
      +bc = below(b, tail)
      +ac = below(first, tail)
      +later = pairwise(tail)
      Equal.trans(Bool, Bool.and(ab, scan(tail, b)), Bool.and(ab, Bool.and(bc, later)),
        Bool.and(Bool.and(ab, ac), Bool.and(bc, later)),
        Equal.cong(Bool, Bool, decision => Bool.and(ab, decision),
          scan(tail, b), pairwise(b <> tail), adjacent_scan_agrees_with_all_pairs(tail, b)),
        redundant(ab, bc, ac, later, l => r => lower_bound(first, b, tail, l, r)))
