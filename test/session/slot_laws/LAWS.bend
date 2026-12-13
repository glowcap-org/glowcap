import Base

# Mint and position identify the same slot across a binding transition.
type Mint is Data:
  Local{}
  Remote{}

type Binding is Data:
  Pending{}
  Fulfilled{}
  Broken{}

type Outcome is Data:
  Fulfill{}
  Break{}

type Slot is Data:
  Cell{mint: Mint, position: Nat, binding: Binding}

type Transition is Data:
  Settled{slot: Slot}
  Refused{}

type Reference is Data:
  NearPromise{position: Nat}
  NearObject{position: Nat}
  FarAnswer{position: Nat}
  FarObject{position: Nat}
  NoReference{}

def reference(slot: Slot) -> Reference:
  match slot:
    case Cell{Local{}, pos, Pending{}}: NearPromise{pos}
    case Cell{Local{}, pos, Fulfilled{}}: NearObject{pos}
    case Cell{Remote{}, pos, Pending{}}: FarAnswer{pos}
    case Cell{Remote{}, pos, Fulfilled{}}: FarObject{pos}
    case Cell{_, _, Broken{}}: NoReference{}

law slots_project_their_minted_wire_roles:
  for +position: Nat
  {[reference(Cell{Local{}, position, Pending{}}),
    reference(Cell{Local{}, position, Fulfilled{}}),
    reference(Cell{Remote{}, position, Pending{}}),
    reference(Cell{Remote{}, position, Fulfilled{}})] ==
    [NearPromise{position}, NearObject{position}, FarAnswer{position}, FarObject{position}] :
    List<&2, Reference>}

law broken_slots_have_no_reference:
  for +mint: Mint
  for +position: Nat
  {reference(Cell{mint, position, Broken{}}) == NoReference{} : Reference}

def settle(slot: Slot, outcome: Outcome) -> Transition:
  match slot outcome:
    case Cell{mint, position, Pending{}} Fulfill{}:
      Settled{Cell{mint, position, Fulfilled{}}}
    case Cell{mint, position, Pending{}} Break{}:
      Settled{Cell{mint, position, Broken{}}}
    case Cell{_, _, Fulfilled{}} _: Refused{}
    case Cell{_, _, Broken{}} _: Refused{}

def terminal(outcome: Outcome) -> Binding:
  match outcome:
    case Fulfill{}: Fulfilled{}
    case Break{}: Broken{}

def settle_again(previous: Transition, outcome: Outcome) -> Transition:
  match previous:
    case Settled{slot}: settle(slot, outcome)
    case Refused{}: Refused{}

law settlement_preserves_mint_and_position:
  for +mint: Mint
  for +position: Nat
  for +outcome: Outcome
  {settle(Cell{mint, position, Pending{}}, outcome) ==
    Settled{Cell{mint, position, terminal(outcome)}} : Transition}

law settlement_refuses_a_second_transition:
  for +mint: Mint
  for +position: Nat
  for +first: Outcome
  for +second: Outcome
  {settle_again(settle(Cell{mint, position, Pending{}}, first), second) ==
    Refused{} : Transition}
