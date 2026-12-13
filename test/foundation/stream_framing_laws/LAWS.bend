import Base
import ../../support/bounded_arithmetic/LAWS.bend as Accounting

# A chunk contributes at most the number of bytes the body still needs.
def consumed(sizes: List<&2, Nat>, +lacking: Nat) -> Nat:
  match sizes:
    case Nil{}: 0n
    case +size <> rest:
      Nat.add(Nat.min(lacking, size), consumed(rest, Nat.sub(lacking, size)))

law chunk_partitions_preserve_the_body_boundary:
  for +sizes: List<&2, Nat>
  for +lacking: Nat
  {consumed(sizes, lacking) == Nat.min(lacking, Accounting.total(sizes)) : Nat}

law a_known_body_is_incomplete_exactly_when_the_chunks_are_short:
  for +sizes: List<&2, Nat>
  for +lacking: Nat
  {Nat.is_lt(0n, Accounting.remainder(sizes, lacking)) ==
    Nat.is_lt(Accounting.total(sizes), lacking) : Bool}
