import Base

def add_right_zero(+a: Nat) -> {Nat.add(a, 0n) == a : Nat}:
  match a:
    case 0n: {==}
    case 1n+p:
      %add_right_zero(p) : {1n+Nat.add(p, 0n) == 1n+_ : Nat}
      {==}

def add_right_successor(+a: Nat, +b: Nat) -> {Nat.add(a, 1n+b) == 1n+Nat.add(a, b) : Nat}:
  match a:
    case 0n: {==}
    case 1n+p:
      %add_right_successor(p, b) : {1n+Nat.add(p, 1n+b) == 1n+_ : Nat}
      {==}

def score_swap(+a: Nat, +b: Nat) -> {Nat.add(a, b) == Nat.add(b, a) : Nat}:
  match a:
    case 0n: Equal.sym(Nat, Nat.add(b, 0n), b, add_right_zero(b))
    case 1n+p:
      Equal.trans(Nat, 1n+Nat.add(p, b), 1n+Nat.add(b, p), Nat.add(b, 1n+p),
        Equal.cong(Nat, Nat, x => 1n+x, Nat.add(p, b), Nat.add(b, p), score_swap(p, b)),
        Equal.sym(Nat, Nat.add(b, 1n+p), 1n+Nat.add(b, p), add_right_successor(b, p)))


def precedes(+cost: Nat, +other: Nat, id_first: Bool) -> Bool:
  Bool.or(Nat.is_lt(cost, other), Bool.and(Nat.is_eq(cost, other), id_first))

law ranking_survives_swap:
  for +a: Nat
  for +b: Nat
  for +c: Nat
  for +d: Nat
  for +id_first: Bool
  {precedes(Nat.add(a, b), Nat.add(c, d), id_first) == precedes(Nat.add(b, a), Nat.add(d, c), id_first) : Bool}

def ranking_survives_swap(a, b, c, d, id_first):
  %score_swap(a, b) : {precedes(Nat.add(a, b), Nat.add(c, d), id_first) == precedes(_, Nat.add(d, c), id_first) : Bool}
  %score_swap(c, d) : {precedes(Nat.add(a, b), Nat.add(c, d), id_first) == precedes(Nat.add(a, b), _, id_first) : Bool}
  {==}

# Feature positions are independent. An omitted position is disabled.
def feature_at(offer: List<&2, Bool>, +position: Nat) -> Bool:
  match offer:
    case Nil{}: False{}
    case feature <> rest:
      match position:
        case 0n: feature
        case 1n+next: feature_at(rest, next)

def shared(left: List<&2, Bool>, right: List<&2, Bool>) -> List<&2, Bool>:
  match left:
    case Nil{}: Nil{}
    case a <> rest_a:
      match right:
        case Nil{}: Nil{}
        case b <> rest_b: Bool.and(a, b) <> shared(rest_a, rest_b)

def no_peer_offer(value: Bool) -> {False{} == Bool.and(value, False{}) : Bool}:
  match value:
    case True{}: {==}
    case False{}: {==}

law only_features_offered_by_both_peers_are_shared:
  for +left: List<&2, Bool>
  for +right: List<&2, Bool>
  for +position: Nat
  {feature_at(shared(left, right), position) ==
   Bool.and(feature_at(left, position), feature_at(right, position)) : Bool}

def only_features_offered_by_both_peers_are_shared(left, right, position):
  match left right position:
    case Nil{} _ _: {==}
    case a <> rest_a Nil{} p: no_peer_offer(feature_at(a <> rest_a, p))
    case a <> rest_a b <> rest_b 0n: {==}
    case a <> rest_a b <> rest_b 1n+next:
      only_features_offered_by_both_peers_are_shared(rest_a, rest_b, next)

# The sum of the two offer indices is encoded by one Later per unit. Wire
# identity breaks a tie. Unmatched pairs do not contribute a candidate.
type Rank is Data:
  Wire{identity: Nat}
  Later{prior: Rank}

type Candidate is Data:
  Unmatched{}
  Shared{rank: Rank}

def earlier(left: Rank, right: Rank) -> Rank:
  match left right:
    case Wire{a} Wire{b}: Wire{Nat.min(a, b)}
    case Wire{a} Later{b}: Wire{a}
    case Later{a} Wire{b}: Wire{b}
    case Later{a} Later{b}: Later{earlier(a, b)}

def lower_or_equal(left: Rank, right: Rank) -> Bool:
  match left right:
    case Wire{a} Wire{b}: Nat.is_le(a, b)
    case Wire{a} Later{b}: True{}
    case Later{a} Wire{b}: False{}
    case Later{a} Later{b}: lower_or_equal(a, b)

def keep_preferred(left: Candidate, right: Candidate) -> Candidate:
  match left right:
    case Unmatched{} Unmatched{}: Unmatched{}
    case Unmatched{} Shared{b}: Shared{b}
    case Shared{a} Unmatched{}: Shared{a}
    case Shared{a} Shared{b}: Shared{earlier(a, b)}

def select(candidates: List<&2, Candidate>) -> Candidate:
  match candidates:
    case Nil{}: Unmatched{}
    case head <> rest: keep_preferred(head, select(rest))

def bounded_by(bound: Rank, candidate: Candidate) -> Bool:
  match candidate:
    case Unmatched{}: True{}
    case Shared{rank}: lower_or_equal(bound, rank)

def bounds_each(+bound: Rank, candidates: List<&2, Candidate>) -> Bool:
  match candidates:
    case Nil{}: True{}
    case head <> rest: Bool.and(bounded_by(bound, head), bounds_each(bound, rest))

def at_score(+score: Nat, identity: Nat) -> Rank:
  match score:
    case 0n: Wire{identity}
    case 1n+prior: Later{at_score(prior, identity)}

def admit_pair(equal: Bool, score: Nat, identity: Nat) -> Candidate:
  match equal:
    case False{}: Unmatched{}
    case True{}: Shared{at_score(score, identity)}

def pairs_at(+identity: Nat, +local_index: Nat, remote: List<&2, Nat>, +remote_index: Nat,
             +after: List<&2, Candidate>) -> List<&2, Candidate>:
  match remote:
    case Nil{}: after
    case other <> rest:
      admit_pair(Nat.is_eq(identity, other), Nat.add(local_index, remote_index), identity) <>
        pairs_at(identity, local_index, rest, 1n+remote_index, after)

def offer_pairs(+local: List<&2, Nat>, +remote: List<&2, Nat>, +index: Nat) -> List<&2, Candidate>:
  match local:
    case Nil{}: Nil{}
    case identity <> tail:
      pairs_at(identity, index, remote, 0n, offer_pairs(tail, remote, 1n+index))

def and_right_true(value: Bool) -> {value == Bool.and(value, True{}) : Bool}:
  match value:
    case True{}: {==}
    case False{}: {==}

def bound_wire(+bound: Nat, +a: Nat, +b: Nat) ->
  {Nat.is_le(bound, Nat.min(a, b)) == Bool.and(Nat.is_le(bound, a), Nat.is_le(bound, b)) : Bool}:
  match bound a b:
    case 0n 0n 0n: {==}
    case 0n 0n 1n+y: {==}
    case 0n 1n+x 0n: {==}
    case 0n 1n+x 1n+y: {==}
    case 1n+c 0n 0n: {==}
    case 1n+c 0n 1n+y: {==}
    case 1n+c 1n+x 0n: no_peer_offer(Nat.is_le(c, x))
    case 1n+c 1n+x 1n+y: bound_wire(c, x, y)

def bound_rank(bound: Rank, a: Rank, b: Rank) ->
  {lower_or_equal(bound, earlier(a, b)) ==
   Bool.and(lower_or_equal(bound, a), lower_or_equal(bound, b)) : Bool}:
  match bound a b:
    case Wire{c} Wire{x} Wire{y}: bound_wire(c, x, y)
    case Wire{c} Wire{x} Later{y}: and_right_true(Nat.is_le(c, x))
    case Wire{c} Later{x} Wire{y}: {==}
    case Wire{c} Later{x} Later{y}: {==}
    case Later{c} Wire{x} Wire{y}: {==}
    case Later{c} Wire{x} Later{y}: {==}
    case Later{c} Later{x} Wire{y}: no_peer_offer(lower_or_equal(c, x))
    case Later{c} Later{x} Later{y}: bound_rank(c, x, y)

def bound_pair(bound: Rank, a: Candidate, b: Candidate) ->
  {bounded_by(bound, keep_preferred(a, b)) == Bool.and(bounded_by(bound, a), bounded_by(bound, b)) : Bool}:
  match a b:
    case Unmatched{} Unmatched{}: {==}
    case Unmatched{} Shared{y}: {==}
    case Shared{x} Unmatched{}: and_right_true(lower_or_equal(bound, x))
    case Shared{x} Shared{y}: bound_rank(bound, x, y)

def bound_selection(+bound: Rank, +candidates: List<&2, Candidate>) ->
  {bounded_by(bound, select(candidates)) == bounds_each(bound, candidates) : Bool}:
  match candidates:
    case Nil{}: {==}
    case head <> rest:
      Equal.trans(Bool, bounded_by(bound, keep_preferred(head, select(rest))),
        Bool.and(bounded_by(bound, head), bounded_by(bound, select(rest))),
        Bool.and(bounded_by(bound, head), bounds_each(bound, rest)),
        bound_pair(bound, head, select(rest)),
        Equal.cong(Bool, Bool, condition => Bool.and(bounded_by(bound, head), condition),
          bounded_by(bound, select(rest)), bounds_each(bound, rest),
          bound_selection(bound, rest)))

law selection_has_exactly_the_common_offers_lower_bounds:
  for +bound: Rank
  for +local: List<&2, Nat>
  for +remote: List<&2, Nat>
  {bounded_by(bound, select(offer_pairs(local, remote, 0n))) ==
   bounds_each(bound, offer_pairs(local, remote, 0n)) : Bool}

def selection_has_exactly_the_common_offers_lower_bounds(bound, local, remote):
  bound_selection(bound, offer_pairs(local, remote, 0n))
