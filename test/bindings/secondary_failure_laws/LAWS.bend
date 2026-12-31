import Base

# Object identity is classified by the caller. Every consequence carries one
# retained identity and a nonnegative count reported by the binding or ABI.
type Failure is Data:
  Primary{}
  Consequence{id: Nat, observed: Nat}

def retained(events: List<&2, Failure>, +capacity: Nat) -> List<&2, Nat>:
  match events capacity:
    case Nil{} _: Nil{}
    case Primary{} <> rest room: retained(rest, room)
    case Consequence{_, _} <> rest 0n: Nil{}
    case Consequence{id, _} <> rest 1n+room: id <> retained(rest, room)

def counted(events: List<&2, Failure>, +room: Nat) -> Nat:
  match events:
    case Nil{}: 0n
    case Primary{} <> rest: counted(rest, room)
    case Consequence{_, observed} <> rest:
      +weight = Nat.max(1n, observed)
      Nat.add(Nat.min(room, weight), counted(rest, Nat.sub(room, weight)))

def eligible(events: List<&2, Failure>) -> List<&2, Nat>:
  match events:
    case Nil{}: Nil{}
    case Primary{} <> rest: eligible(rest)
    case Consequence{id, _} <> rest: id <> eligible(rest)

def take(rows: List<&2, Nat>, capacity: Nat) -> List<&2, Nat>:
  match rows capacity:
    case Nil{} _: Nil{}
    case _ 0n: Nil{}
    case row <> rest 1n+room: row <> take(rest, room)

def length(rows: List<&2, Nat>) -> Nat:
  match rows:
    case Nil{}: 0n
    case _ <> rest: 1n+length(rest)

def weight(events: List<&2, Failure>) -> Nat:
  match events:
    case Nil{}: 0n
    case Primary{} <> rest: weight(rest)
    case Consequence{_, observed} <> rest: Nat.add(Nat.max(1n, observed), weight(rest))

law retention_keeps_the_first_eligible_identities_in_order:
  for +events: List<&2, Failure>
  for +capacity: Nat
  {retained(events, capacity) == take(eligible(events), capacity) : List<&2, Nat>}

law retention_is_bounded_by_capacity:
  for +events: List<&2, Failure>
  for +capacity: Nat
  {length(retained(events, capacity)) == Nat.min(capacity, length(eligible(events))) : Nat}

law observed_count_includes_unretained_failures_up_to_its_ceiling:
  for +events: List<&2, Failure>
  for +room: Nat
  {counted(events, room) == Nat.min(room, weight(events)) : Nat}

law reporting_the_primary_leaves_retention_unchanged:
  for +before: List<&2, Failure>
  for +after: List<&2, Failure>
  for +capacity: Nat
  {retained(List.append(&2, Failure, before, Primary{} <> after), capacity) ==
   retained(List.append(&2, Failure, before, after), capacity) : List<&2, Nat>}

law reporting_the_primary_leaves_the_count_unchanged:
  for +before: List<&2, Failure>
  for +after: List<&2, Failure>
  for +room: Nat
  {counted(List.append(&2, Failure, before, Primary{} <> after), room) ==
   counted(List.append(&2, Failure, before, after), room) : Nat}

# In the browser, a creation result can outlive the foreign error slot.
# Track the full rollback (primary, retained identities, total count)
# until recovery consumes it. The ambient slot can change independently.
type CreationResult is Data:
  Rollback{code: Nat, causes: List<&2, Nat>, count: Nat}

type Saved is Data:
  Saved{creation: CreationResult, ambient: CreationResult}

def capture(+primary: Nat, +events: List<&2, Failure>, capacity: Nat, room: Nat) -> Saved:
  +result: CreationResult = Rollback{primary, retained(events, capacity), counted(events, room)}
  Saved{result, result}

def later(operations: List<&2, CreationResult>, +saved: Saved) -> Saved:
  match operations saved:
    case Nil{} _: saved
    case result <> rest Saved{creation, _}: later(rest, Saved{creation, result})

def recover(+saved: Saved) -> CreationResult:
  match saved:
    case Saved{creation, _}: creation

law creation_recovery_keeps_the_original_rollback:
  for +primary: Nat
  for +events: List<&2, Failure>
  for +capacity: Nat
  for +room: Nat
  for +operations: List<&2, CreationResult>
  {recover(later(operations, capture(primary, events, capacity, room))) ==
   Rollback{primary, take(eligible(events), capacity), Nat.min(room, weight(events))} : CreationResult}
