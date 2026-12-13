import Base
import ./LAWS.bend as L

def L.a_missing_value_seeds_zero_and_inherits(): {==}

def L.a_supplied_implicit_value_is_kept_for_future_edits(value): {==}

def L.the_last_edit_replaces_the_value_and_makes_it_explicit(earlier, original, value):
  match earlier:
    case Nil{}: {==}
    case edit <> rest: L.the_last_edit_replaces_the_value_and_makes_it_explicit(rest, L.write(original, edit), value)
