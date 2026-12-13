import Base
import ./LAWS.bend as L

def L.an_empty_override_keeps_insertion_order(rows): {==}

def L.a_missing_id_does_not_change_the_order(id, rows, override, absent):
  +skipped = L.order(override, rows)
  %absent : {
    L.select(L.contains(id, rows), id <> L.order(override, L.without(id, rows)), skipped) ==
      L.select(_, id <> L.order(override, L.without(id, rows)), skipped) : List<&2, Nat>}
  {==}

def L.a_listed_row_leads_the_remaining_order(id, rows, override, present):
  +skipped = L.order(override, rows)
  %present : {
    L.select(L.contains(id, rows), id <> L.order(override, L.without(id, rows)), skipped) ==
      L.select(_, id <> L.order(override, L.without(id, rows)), skipped) : List<&2, Nat>}
  {==}

law kept_row_cannot_add_the_removed_id:
  for +remove: Bool
  for +id: Nat
  for +row: Nat
  for +rest: List<&2, Nat>
  for same: {Nat.is_eq(id, row) == remove : Bool}
  for absent: {L.contains(id, rest) == False{} : Bool}
  {L.contains(id, L.keep(remove, row, rest)) == False{} : Bool}

def kept_row_cannot_add_the_removed_id(remove, id, row, rest, same, absent):
  match remove:
    case True{}: absent
    case False{}:
      Equal.trans(Bool, Bool.or(Nat.is_eq(id, row), L.contains(id, rest)), L.contains(id, rest), False{},
        Equal.cong(Bool, Bool, found => Bool.or(found, L.contains(id, rest)),
          Nat.is_eq(id, row), False{}, same),
        absent)

def L.placing_a_row_leaves_no_second_copy_to_select(rows, id):
  match rows:
    case Nil{}: {==}
    case row <> rest:
      kept_row_cannot_add_the_removed_id(
        Nat.is_eq(id, row), id, row, L.without(id, rest), {==},
        L.placing_a_row_leaves_no_second_copy_to_select(rest, id))

law kept_head_stays_before_the_suffix:
  for +remove: Bool
  for +row: Nat
  for +before: List<&2, Nat>
  for +after: List<&2, Nat>
  {L.keep(remove, row, List.append(&2, Nat, before, after)) ==
    List.append(&2, Nat, L.keep(remove, row, before), after) : List<&2, Nat>}

def kept_head_stays_before_the_suffix(remove, row, before, after):
  match remove:
    case True{}: {==}
    case False{}: {==}

def L.filtering_keeps_each_insertion_segment_in_place(left, right, id):
  match left:
    case Nil{}: {==}
    case row <> rest:
      +remove = Nat.is_eq(id, row)
      +before = L.without(id, rest)
      +after = L.without(id, right)
      +joined = L.without(id, List.append(&2, Nat, rest, right))
      +separate = List.append(&2, Nat, before, after)
      Equal.trans(List<&2, Nat>, L.keep(remove, row, joined), L.keep(remove, row, separate),
        List.append(&2, Nat, L.keep(remove, row, before), after),
        Equal.cong(List<&2, Nat>, List<&2, Nat>, tail => L.keep(remove, row, tail),
          joined, separate, L.filtering_keeps_each_insertion_segment_in_place(rest, right, id)),
        kept_head_stays_before_the_suffix(remove, row, before, after))

def L.removing_an_id_preserves_a_different_row(id, row, different):
  %different : {L.keep(Nat.is_eq(id, row), row, Nil{}) == L.keep(_, row, Nil{}) : List<&2, Nat>}
  {==}
