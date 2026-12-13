import Base
import ./LAWS.bend as L

def L.the_lower_ranked_seat_keeps_the_inbound_from_the_higher_ranked_seat(lower, gap):
  match lower:
    case 0n: {==}
    case 1n+rest: L.the_lower_ranked_seat_keeps_the_inbound_from_the_higher_ranked_seat(rest, gap)

def L.the_higher_ranked_seat_keeps_its_outbound(lower, gap):
  match lower:
    case 0n: {==}
    case 1n+rest: L.the_higher_ranked_seat_keeps_its_outbound(rest, gap)

def L.a_tie_aborts_the_inbound_at_each_seat(rank):
  match rank:
    case 0n: {==}
    case 1n+rest: L.a_tie_aborts_the_inbound_at_each_seat(rest)
