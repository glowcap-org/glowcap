import Base

# Values are opaque identities. The bound stores a supplied value verbatim,
# while the timeline decides whether to use it or inherit from context.
type Bound is Data:
  Bound{value: Nat, explicit: Bool}

type Seed is Data:
  Default{}
  Supplied{value: Nat}
  Edited{value: Nat}

def seed(choice: Seed) -> Bound:
  match choice:
    case Default{}: Bound{0n, False{}}
    case Supplied{value}: Bound{value, False{}}
    case Edited{value}: Bound{value, True{}}

def write(bound: Bound, value: Nat) -> Bound:
  seed(Edited{value})

def replay(history: List<&2, Nat>, +bound: Bound) -> Bound:
  match history:
    case Nil{}: bound
    case value <> rest: replay(rest, write(bound, value))

law a_missing_value_seeds_zero_and_inherits:
  {seed(Default{}) == Bound{0n, False{}} : Bound}

law a_supplied_implicit_value_is_kept_for_future_edits:
  for +value: Nat
  {seed(Supplied{value}) == Bound{value, False{}} : Bound}

law the_last_edit_replaces_the_value_and_makes_it_explicit:
  for +earlier: List<&2, Nat>
  for +original: Bound
  for +value: Nat
  {replay(List.append(&2, Nat, earlier, value <> Nil{}), original) ==
    Bound{value, True{}} : Bound}
