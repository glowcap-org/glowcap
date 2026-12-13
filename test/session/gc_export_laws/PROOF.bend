import Base
import ./LAWS.bend as L

def L.corresponding_positive_deltas_are_accepted(entries):
  match entries:
    case Nil{}: {==}
    case L.Debit{_, _} <> rest: L.corresponding_positive_deltas_are_accepted(rest)

def L.unpaired_position_is_refused(entries, position, suffix):
  match entries:
    case Nil{}: {==}
    case L.Debit{_, _} <> rest: L.unpaired_position_is_refused(rest, position, suffix)

def L.unpaired_delta_is_refused(entries, delta, suffix):
  match entries:
    case Nil{}: {==}
    case L.Debit{_, _} <> rest: L.unpaired_delta_is_refused(rest, delta, suffix)

def L.zero_delta_is_refused_after_any_valid_prefix(prefix, position, suffix):
  match prefix:
    case Nil{}: {==}
    case L.Debit{_, _} <> rest: L.zero_delta_is_refused_after_any_valid_prefix(rest, position, suffix)
