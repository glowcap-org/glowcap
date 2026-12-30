import Base

# The first session seeds the scan. The candidate represents any prefix,
# including sessions already closing. A closing winner gives back its
# memory on release, so it must not be skipped in favor of a live session.
type Candidate is Data:
  Holding{bytes: Nat, live: Bool}

def select(+larger: Bool, first: Candidate, next: Candidate) -> Candidate:
  match larger:
    case True{}: next
    case False{}: first

def consider(+first: Candidate, +next: Candidate) -> Candidate:
  match first next:
    case Holding{a, x} Holding{b, y}:
      select(Nat.is_lt(a, b), Holding{a, x}, Holding{b, y})

def bytes(+candidate: Candidate) -> Nat:
  match candidate:
    case Holding{amount, _}: amount

# The invariant after each comparison, for every size and lifecycle.
law one_more_session_preserves_the_maximum:
  for +a: Nat
  for +b: Nat
  for +x: Bool
  for +y: Bool
  {bytes(consider(Holding{a, x}, Holding{b, y})) == Nat.max(a, b) : Nat}

law a_tie_keeps_the_first_session:
  for +a: Nat
  for +x: Bool
  for +y: Bool
  {consider(Holding{a, x}, Holding{a, y}) == Holding{a, x} : Candidate}

def end(+outstanding: Bool, +winner: Candidate) -> Bool:
  match outstanding winner:
    case True{} _: False{}
    case False{} Holding{_, live}: live

law a_previous_ending_waits_for_release:
  for +winner: Candidate
  {end(True{}, winner) == False{} : Bool}

law only_a_live_winner_is_ended:
  for +amount: Nat
  for +live: Bool
  {end(False{}, Holding{amount, live}) == live : Bool}
