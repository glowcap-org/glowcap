import Base
import ./LAWS.bend as L
import ../../support/bounded_arithmetic/LAWS.bend as Accounting
import ../../support/bounded_arithmetic/PROOF.bend as Proof

def L.chunk_partitions_preserve_the_body_boundary(sizes, lacking):
  match sizes lacking:
    case Nil{} 0n: {==}
    case Nil{} 1n+n: {==}
    case size <> rest n:
      %Proof.bounded_sum(n, size, Accounting.total(rest)) : {
        Nat.add(Nat.min(n, size), L.consumed(rest, Nat.sub(n, size))) == _ : Nat}
      %L.chunk_partitions_preserve_the_body_boundary(rest, Nat.sub(n, size)) : {
        Nat.add(Nat.min(n, size), L.consumed(rest, Nat.sub(n, size))) == Nat.add(Nat.min(n, size), _) : Nat}
      {==}

law positive_remainder:
  for +held: Nat
  for +spent: Nat
  {Nat.is_lt(0n, Nat.sub(held, spent)) == Nat.is_lt(spent, held) : Bool}

def positive_remainder(held, spent):
  match held spent:
    case 0n 0n: {==}
    case 0n 1n+s: {==}
    case 1n+h 0n: {==}
    case 1n+h 1n+s: positive_remainder(h, s)

def L.a_known_body_is_incomplete_exactly_when_the_chunks_are_short(sizes, lacking):
  Equal.trans(Bool,
    Nat.is_lt(0n, Accounting.remainder(sizes, lacking)),
    Nat.is_lt(0n, Nat.sub(lacking, Accounting.total(sizes))),
    Nat.is_lt(Accounting.total(sizes), lacking),
    Equal.cong(Nat, Bool, left => Nat.is_lt(0n, left),
      Accounting.remainder(sizes, lacking), Nat.sub(lacking, Accounting.total(sizes)),
      Accounting.remainder_matches_total(sizes, lacking)),
    positive_remainder(lacking, Accounting.total(sizes)))

def L.growth_covers_the_append_and_preserves_usable_slack(needed, extra, remaining):
  match needed:
    case 0n: {==}
    case 1n+n:
      %L.growth_covers_the_append_and_preserves_usable_slack(n, extra, remaining) : {
        1n+L.grant(n, extra, remaining) == 1n+_ : Nat}
      {==}

def L.growth_and_the_unreserved_suffix_exactly_fill_the_frame(needed, extra, remaining):
  match needed extra remaining:
    case 0n 0n 0n: {==}
    case 0n 0n 1n+r: {==}
    case 0n 1n+e 0n: {==}
    case 0n 1n+e 1n+r:
      %L.growth_and_the_unreserved_suffix_exactly_fill_the_frame(0n, e, r) : {
        1n+Nat.add(L.grant(0n, e, r), Nat.sub(r, e)) == 1n+_ : Nat}
      {==}
    case 1n+n e r:
      %L.growth_and_the_unreserved_suffix_exactly_fill_the_frame(n, e, r) : {
        1n+Nat.add(L.grant(n, e, r), Nat.sub(r, e)) == 1n+_ : Nat}
      {==}
