import Base

# CapTP "op:gc-exports": the release vectors must correspond element for
# element, and each wire delta must be positive. Positions are opaque here.
# Session authority, bootstrap handling, and fixed-width overflow have Zig
# witnesses. Per-position subtraction is owned by the accounting laws.
type Debit is Data:
  Debit{position: Nat, delta_minus_one: Nat}

def positions(+entries: List<&2, Debit>) -> List<&2, Nat>:
  match entries:
    case Nil{}: Nil{}
    case Debit{position, _} <> rest: position <> positions(rest)

def deltas(+entries: List<&2, Debit>) -> List<&2, Nat>:
  match entries:
    case Nil{}: Nil{}
    case Debit{_, predecessor} <> rest: (1n+predecessor) <> deltas(rest)

def accepts(+positions: List<&2, Nat>, +deltas: List<&2, Nat>) -> Bool:
  match positions deltas:
    case Nil{} Nil{}: True{}
    case _ <> rest delta <> remaining:
      match delta:
        case 0n: False{}
        case 1n+_: accepts(rest, remaining)
    case _ _: False{}

law corresponding_positive_deltas_are_accepted:
  for +entries: List<&2, Debit>
  {accepts(positions(entries), deltas(entries)) == True{} : Bool}

law unpaired_position_is_refused:
  for +entries: List<&2, Debit>
  for +position: Nat
  for +suffix: List<&2, Nat>
  {accepts(List.append(&2, Nat, positions(entries), position <> suffix), deltas(entries)) == False{} : Bool}

law unpaired_delta_is_refused:
  for +entries: List<&2, Debit>
  for +delta: Nat
  for +suffix: List<&2, Nat>
  {accepts(positions(entries), List.append(&2, Nat, deltas(entries), delta <> suffix)) == False{} : Bool}

law zero_delta_is_refused_after_any_valid_prefix:
  for +prefix: List<&2, Debit>
  for +position: Nat
  for +suffix: List<&2, Debit>
  {accepts(List.append(&2, Nat, positions(prefix), position <> positions(suffix)),
           List.append(&2, Nat, deltas(prefix), 0n <> deltas(suffix))) == False{} : Bool}
