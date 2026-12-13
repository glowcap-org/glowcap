import Base

# A fixed-width Public Identifier is represented by its unsigned big-endian
# rank. Zig witnesses the byte-order comparison and matching by dial target.
type Seat is Data:
  First{}
  Second{}

def abort_inbound(+outbound: Nat, +inbound: Nat) -> Bool:
  Bool.not(Nat.is_lt(outbound, inbound))

def keeper(+abort: Bool, +outbound: Seat, +inbound: Seat) -> Seat:
  match abort:
    case True{}: outbound
    case False{}: inbound

law the_lower_ranked_seat_keeps_the_inbound_from_the_higher_ranked_seat:
  for +lower: Nat
  for +gap: Nat
  {keeper(abort_inbound(lower, Nat.add(lower, 1n+gap)), First{}, Second{}) == Second{} : Seat}

law the_higher_ranked_seat_keeps_its_outbound:
  for +lower: Nat
  for +gap: Nat
  {keeper(abort_inbound(Nat.add(lower, 1n+gap), lower), Second{}, First{}) == Second{} : Seat}

law a_tie_aborts_the_inbound_at_each_seat:
  for +rank: Nat
  {abort_inbound(rank, rank) == True{} : Bool}
