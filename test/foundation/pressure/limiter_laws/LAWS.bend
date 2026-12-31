import Base

# The numbers here have no top, so these laws say nothing about a count that
# nears the top of a `u64`. The Zig sweep owns that.

# Whether a level has come up to a mark.
def reaches(+mark: Nat, +level: Nat) -> Bool:
  match mark level:
    case 0n _: True{}
    case 1n+_ 0n: False{}
    case 1n+m 1n+l: reaches(m, l)

# New work is refused exactly when kept bytes have come up to the soft limit,
# so refusing ends with the first byte given back below it.
law new_work_is_refused_at_or_above_the_soft_limit:
  for +soft: Nat
  for +excess: Nat
  {reaches(soft, Nat.add(soft, excess)) == True{} : Bool}

law new_work_is_not_refused_below_the_soft_limit:
  for +kept: Nat
  for +gap: Nat
  {reaches(1n+Nat.add(kept, gap), kept) == False{} : Bool}

# A request fits when the bytes counted in its own room stay within it. Each
# kind of byte is counted in a room of its own, so no kind takes another's.
def fits(+ceiling: Nat, +counted: Nat, +bytes: Nat) -> Bool:
  reaches(Nat.add(counted, bytes), ceiling)

law a_request_within_its_ceiling_fits:
  for +counted: Nat
  for +bytes: Nat
  for +slack: Nat
  {fits(Nat.add(Nat.add(counted, bytes), slack), counted, bytes) == True{} : Bool}

law a_request_past_its_ceiling_is_refused:
  for +counted: Nat
  for +room: Nat
  for +excess: Nat
  {fits(Nat.add(counted, room), counted, Nat.add(room, 1n+excess)) == False{} : Bool}

# A request refused by its ceiling waits for a level: the ceiling less its
# bytes. Waiting ends exactly there, and the limiter names the bytes counted
# above it. A request for nothing counts nothing and never waits, so the
# second law is for requests of at least one byte.
law waiting_ends_at_the_level_named:
  for +level: Nat
  for +bytes: Nat
  {fits(Nat.add(level, bytes), level, bytes) == True{} : Bool}

law one_byte_above_the_level_named_still_waits:
  for +level: Nat
  for +bytes: Nat
  {fits(Nat.add(level, 1n+bytes), 1n+level, 1n+bytes) == False{} : Bool}

# New work no larger than the band fits under the hard limit from anywhere
# below the soft limit, so only the soft limit turns it away. Here the soft limit
# is one past `kept` and `gap`, and the band is `bytes` and `slack`.
law new_work_within_the_band_fits_from_below_the_soft_limit:
  for +kept: Nat
  for +gap: Nat
  for +bytes: Nat
  for +slack: Nat
  {fits(Nat.add(1n+Nat.add(kept, gap), Nat.add(bytes, slack)), kept, bytes) == True{} : Bool}
