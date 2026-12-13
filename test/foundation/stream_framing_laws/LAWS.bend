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

# One growth after the length is known. Needed includes the prefix and
# bytes arriving now. Extra is the geometric policy's spare capacity after
# saturation. Remaining counts bytes to the end of this frame. The sums
# model representable sizes. Allocation failures stay with the Zig witness.
def grant(+needed: Nat, extra: Nat, remaining: Nat) -> Nat:
  Nat.min(Nat.add(needed, extra), Nat.add(needed, remaining))

law growth_covers_the_append_and_preserves_usable_slack:
  for +needed: Nat
  for +extra: Nat
  for +remaining: Nat
  {grant(needed, extra, remaining) == Nat.add(needed, Nat.min(extra, remaining)) : Nat}

law growth_and_the_unreserved_suffix_exactly_fill_the_frame:
  for +needed: Nat
  for +extra: Nat
  for +remaining: Nat
  {Nat.add(grant(needed, extra, remaining), Nat.sub(remaining, extra)) == Nat.add(needed, remaining) : Nat}
