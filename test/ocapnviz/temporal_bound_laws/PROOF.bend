import Base
import ./LAWS.bend as L

def L.missing_and_supplied_bounds_inherit_until_the_first_edit(value,later): {==}

def L.the_last_edit_replaces_the_value_and_makes_it_explicit(earlier, original, value):
  match earlier:
    case Nil{}: {==}
    case edit <> rest: L.the_last_edit_replaces_the_value_and_makes_it_explicit(rest, L.write(original, edit), value)
