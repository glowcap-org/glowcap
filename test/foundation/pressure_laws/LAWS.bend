import Base

# The numbers here have no top, so these laws say nothing about a count that
# nears the top of a `u64`. The Zig sweep owns that.

# Whether a level has come up to a mark.
def reaches(+mark: Nat, +level: Nat) -> Bool:
  match mark level:
    case 0n _: True{}
    case 1n+_ 0n: False{}
    case 1n+m 1n+l: reaches(m, l)

# A latch turns on when its level reaches the upper mark, turns off when the
# level falls to the lower mark, and keeps its state between the two.
def latch(+was: Bool, +level: Nat, +lower: Nat, +upper: Nat) -> Bool:
  Bool.or(reaches(upper, level), Bool.and(was, reaches(1n+lower, level)))

law a_latch_is_on_at_or_above_its_upper_mark:
  for +was: Bool
  for +lower: Nat
  for +upper: Nat
  for +excess: Nat
  {latch(was, Nat.add(upper, excess), lower, upper) == True{} : Bool}

law a_latch_is_off_at_or_below_its_lower_mark:
  for +was: Bool
  for +level: Nat
  for +gap: Nat
  for +band: Nat
  {latch(was, level, Nat.add(level, gap), 1n+Nat.add(level, band)) == False{} : Bool}

# Between the marks the level alone decides nothing, so a limiter near the line
# does not switch on every request.
law a_latch_keeps_its_state_between_the_marks:
  for +was: Bool
  for +lower: Nat
  for +above: Nat
  for +below: Nat
  {latch(was, 1n+Nat.add(lower, above), lower, 1n+Nat.add(1n+Nat.add(lower, above), below)) == was : Bool}

# The latch after a history of levels, each given by its excess over the
# lower mark.
def after(excesses: List<&2, Nat>, +was: Bool, +lower: Nat, +upper: Nat) -> Bool:
  match excesses:
    case Nil{}: was
    case +excess <> rest: after(rest, latch(was, 1n+Nat.add(lower, excess), lower, upper), lower, upper)

# Whatever the levels do above the resume point, refusing lasts. Only the
# owner ends it sooner, by reporting that it is drained or by moving the
# marks, and the Zig test owns both.
law refusing_lasts_through_every_history_above_the_lower_mark:
  for +excesses: List<&2, Nat>
  for +lower: Nat
  for +upper: Nat
  {after(excesses, True{}, lower, upper) == True{} : Bool}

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
# below the soft limit, so only the latch turns it away. Here the soft limit
# is one past `kept` and `gap`, and the band is `bytes` and `slack`.
law new_work_within_the_band_fits_from_below_the_soft_limit:
  for +kept: Nat
  for +gap: Nat
  for +bytes: Nat
  for +slack: Nat
  {fits(Nat.add(1n+Nat.add(kept, gap), Nat.add(bytes, slack)), kept, bytes) == True{} : Bool}
