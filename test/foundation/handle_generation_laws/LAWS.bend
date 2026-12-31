import Base

# Remaining counts fresh generations the same index can still mint.
type Row is Data:
  Live{generation: Nat, remaining: Nat}
  Retired{}

def advances(steps: Nat, row: Row) -> Row:
  match steps row:
    case 0n _: row
    case 1n+_ Retired{}: Retired{}
    case 1n+_ Live{_, 0n}: Retired{}
    case 1n+steps Live{generation, 1n+remaining}: advances(steps, Live{1n+generation, remaining})

def recognizes(old: Nat, row: Row) -> Bool:
  match row:
    case Retired{}: False{}
    case Live{generation, _}: Nat.is_eq(old, generation)

law a_freed_generation_never_matches:
  for +old: Nat
  for +remaining: Nat
  for +steps: Nat
  {recognizes(old, advances(1n+steps, Live{old, remaining})) == False{} : Bool}

# Each unread handle either resolves to this exact registration or has
# expired. A later occupant of the slot cannot change that verdict.
type Entry is Data:
  Waiting{id: Nat}
  Gone{}

def occupied(rows: List<&2, Entry>) -> Nat:
  match rows:
    case Nil{}: 0n
    case _ <> rest: 1n+occupied(rest)

def retired(rows: List<&2, Entry>) -> Nat:
  match rows:
    case Nil{}: 0n
    case Gone{} <> rest: 1n+retired(rest)
    case Waiting{_} <> rest: retired(rest)

def survivors(rows: List<&2, Entry>) -> List<&2, Nat>:
  match rows:
    case Nil{}: Nil{}
    case Gone{} <> rest: survivors(rest)
    case Waiting{id} <> rest: id <> survivors(rest)

def size(ids: List<&2, Nat>) -> Nat:
  match ids:
    case Nil{}: 0n
    case _ <> rest: 1n+size(rest)

def drain(turns: Nat, rows: List<&2, Entry>) -> List<&2, Nat>:
  match turns rows:
    case 0n _: Nil{}
    case 1n+_ Nil{}: Nil{}
    case 1n+n Gone{} <> rest: drain(1n+n, rest)
    case 1n+n Waiting{id} <> rest: id <> drain(n, rest)

law unread_slots_account_for_every_request:
  for +rows: List<&2, Entry>
  {occupied(rows) == Nat.add(retired(rows), size(survivors(rows))) : Nat}

# At a park, the Host takes one turn per live request. Anything requeued
# during the pass belongs to a later pass, even if every attempt refused.
law one_pass_delivers_only_the_original_live_requests_in_order:
  for +rows: List<&2, Entry>
  for +later: List<&2, Entry>
  {drain(size(survivors(rows)), List.append(&2, Entry, rows, later)) == survivors(rows) : List<&2, Nat>}
