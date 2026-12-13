import Base
import ./LAWS.bend as L

def L.counted_body_leaves_the_exact_suffix(kind, payload, suffix):
  match payload:
    case Nil{}: {==}
    case byte <> rest:
      %L.counted_body_leaves_the_exact_suffix(kind, rest, suffix) : {
        L.prepend(L.read_body(L.width(rest), List.append(&2, Nat, rest, suffix), kind), byte) ==
        L.prepend(_, byte) : L.LeafRead}
      {==}

def L.insufficient_bytes_are_refused(kind, bytes, missing_minus_one):
  match bytes:
    case Nil{}: {==}
    case byte <> rest:
      %L.insufficient_bytes_are_refused(kind, rest, missing_minus_one) : {
        L.prepend(L.read_body(Nat.add(L.width(rest), 1n+missing_minus_one), rest, kind), byte) ==
        L.prepend(_, byte) : L.LeafRead}
      {==}
