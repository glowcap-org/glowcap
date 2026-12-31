import Base
import ./LAWS.bend as L
import ../../support/bounded_arithmetic/PROOF.bend as Bounded

def L.retention_keeps_the_first_eligible_identities_in_order(events, capacity):
  match events capacity:
    case Nil{} 0n: {==}
    case Nil{} 1n+room: {==}
    case L.Primary{} <> rest room: L.retention_keeps_the_first_eligible_identities_in_order(rest, room)
    case L.Consequence{id, _} <> rest 0n: {==}
    case L.Consequence{id, _} <> rest 1n+room:
      %L.retention_keeps_the_first_eligible_identities_in_order(rest, room) : {
        id <> L.retained(rest, room) == id <> _ : List<&2, Nat>}
      {==}

def L.retention_is_bounded_by_capacity(events, capacity):
  match events capacity:
    case Nil{} 0n: {==}
    case Nil{} 1n+room: {==}
    case L.Primary{} <> rest room: L.retention_is_bounded_by_capacity(rest, room)
    case L.Consequence{_, _} <> rest 0n: {==}
    case L.Consequence{_, _} <> rest 1n+room:
      %L.retention_is_bounded_by_capacity(rest, room) : {
        1n+L.length(L.retained(rest, room)) == 1n+_ : Nat}
      {==}

def L.observed_count_includes_unretained_failures_up_to_its_ceiling(events, room):
  match events room:
    case Nil{} 0n: {==}
    case Nil{} 1n+remaining: {==}
    case L.Primary{} <> rest remaining:
      L.observed_count_includes_unretained_failures_up_to_its_ceiling(rest, remaining)
    case L.Consequence{_, observed} <> rest remaining:
      +charge = Nat.max(1n, observed)
      %Bounded.bounded_sum(remaining, charge, L.weight(rest)) : {
        Nat.add(Nat.min(remaining, charge), L.counted(rest, Nat.sub(remaining, charge))) == _ : Nat}
      %L.observed_count_includes_unretained_failures_up_to_its_ceiling(rest, Nat.sub(remaining, charge)) : {
        Nat.add(Nat.min(remaining, charge), L.counted(rest, Nat.sub(remaining, charge))) ==
        Nat.add(Nat.min(remaining, charge), _) : Nat}
      {==}

def L.reporting_the_primary_leaves_retention_unchanged(before, after, capacity):
  match before capacity:
    case Nil{} _: {==}
    case L.Primary{} <> rest room: L.reporting_the_primary_leaves_retention_unchanged(rest, after, room)
    case L.Consequence{_, _} <> rest 0n: {==}
    case L.Consequence{id, _} <> rest 1n+room:
      %L.reporting_the_primary_leaves_retention_unchanged(rest, after, room) : {
        id <> L.retained(List.append(&2, L.Failure, rest, L.Primary{} <> after), room) == id <> _ : List<&2, Nat>}
      {==}

def L.reporting_the_primary_leaves_the_count_unchanged(before, after, room):
  match before:
    case Nil{}: {==}
    case L.Primary{} <> rest: L.reporting_the_primary_leaves_the_count_unchanged(rest, after, room)
    case L.Consequence{_, observed} <> rest:
      +charge = Nat.max(1n, observed)
      +remaining = Nat.sub(room, charge)
      %L.reporting_the_primary_leaves_the_count_unchanged(rest, after, remaining) : {
        Nat.add(Nat.min(room, charge), L.counted(List.append(&2, L.Failure, rest, L.Primary{} <> after), remaining)) ==
        Nat.add(Nat.min(room, charge), _) : Nat}
      {==}

def saved_result(operations: List<&2, L.CreationResult>, +creation: L.CreationResult, ambient: L.CreationResult) ->
    {L.recover(L.later(operations, L.Saved{creation, ambient})) == creation : L.CreationResult}:
  match operations:
    case Nil{}: {==}
    case result <> rest: saved_result(rest, creation, result)

def L.creation_recovery_keeps_the_original_rollback(primary, events, capacity, room, operations):
  %L.retention_keeps_the_first_eligible_identities_in_order(events, capacity) : {
    L.recover(L.later(operations, L.capture(primary, events, capacity, room))) ==
    L.Rollback{primary, _, Nat.min(room, L.weight(events))} : L.CreationResult}
  %L.observed_count_includes_unretained_failures_up_to_its_ceiling(events, room) : {
    L.recover(L.later(operations, L.capture(primary, events, capacity, room))) ==
    L.Rollback{primary, L.retained(events, capacity), _} : L.CreationResult}
  +result: L.CreationResult = L.Rollback{primary, L.retained(events, capacity), L.counted(events, room)}
  saved_result(operations, result, result)
