import Base

# Naturals are interned row IDs. Insertion order describes the current rows.
# An override places an existing row once, then leaves the unlisted rows in
# insertion order. An absent override is treated as an empty selection.
def contains(+id: Nat, rows: List<&2, Nat>) -> Bool:
  match rows:
    case Nil{}: False{}
    case row <> rest: Bool.or(Nat.is_eq(id, row), contains(id, rest))

def keep(remove: Bool, row: Nat, rest: List<&2, Nat>) -> List<&2, Nat>:
  match remove:
    case True{}: rest
    case False{}: row <> rest

def without(+id: Nat, rows: List<&2, Nat>) -> List<&2, Nat>:
  match rows:
    case Nil{}: Nil{}
    case +row <> rest: keep(Nat.is_eq(id, row), row, without(id, rest))

def select(present: Bool, listed: List<&2, Nat>, skipped: List<&2, Nat>) -> List<&2, Nat>:
  match present:
    case True{}: listed
    case False{}: skipped

def order(override: List<&2, Nat>, +rows: List<&2, Nat>) -> List<&2, Nat>:
  match override:
    case Nil{}: rows
    case +id <> +rest:
      select(contains(id, rows), id <> order(rest, without(id, rows)), order(rest, rows))

law an_empty_override_keeps_insertion_order:
  for +rows: List<&2, Nat>
  {order(Nil{}, rows) == rows : List<&2, Nat>}

law a_missing_id_does_not_change_the_order:
  for +id: Nat
  for +rows: List<&2, Nat>
  for +override: List<&2, Nat>
  for absent: {contains(id, rows) == False{} : Bool}
  {order(id <> override, rows) == order(override, rows) : List<&2, Nat>}

law a_listed_row_leads_the_remaining_order:
  for +id: Nat
  for +rows: List<&2, Nat>
  for +override: List<&2, Nat>
  for present: {contains(id, rows) == True{} : Bool}
  {order(id <> override, rows) == id <> order(override, without(id, rows)) : List<&2, Nat>}

law placing_a_row_leaves_no_second_copy_to_select:
  for +rows: List<&2, Nat>
  for +id: Nat
  {contains(id, without(id, rows)) == False{} : Bool}

law filtering_keeps_each_insertion_segment_in_place:
  for +left: List<&2, Nat>
  for +right: List<&2, Nat>
  for +id: Nat
  {without(id, List.append(&2, Nat, left, right)) ==
    List.append(&2, Nat, without(id, left), without(id, right)) : List<&2, Nat>}

law removing_an_id_preserves_a_different_row:
  for +id: Nat
  for +row: Nat
  for different: {Nat.is_eq(id, row) == False{} : Bool}
  {without(id, row <> Nil{}) == row <> Nil{} : List<&2, Nat>}
