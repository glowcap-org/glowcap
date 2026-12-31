import Base

# The first session seeds the scan. The candidate represents any prefix,
# including sessions already closing. A closing winner gives back its
# memory on release, so it must not be skipped in favor of a live session.
type Candidate is Data:
  Holding{bytes: Nat, live: Bool}

def select(+larger: Bool, first: Candidate, next: Candidate) -> Candidate:
  match larger:
    case True{}: next
    case False{}: first

def consider(+first: Candidate, +next: Candidate) -> Candidate:
  match first next:
    case Holding{a, x} Holding{b, y}:
      select(Nat.is_lt(a, b), Holding{a, x}, Holding{b, y})

def bytes(+candidate: Candidate) -> Nat:
  match candidate:
    case Holding{amount, _}: amount

# The invariant after each comparison, for every size and lifecycle.
law one_more_session_preserves_the_maximum:
  for +a: Nat
  for +b: Nat
  for +x: Bool
  for +y: Bool
  {bytes(consider(Holding{a, x}, Holding{b, y})) == Nat.max(a, b) : Nat}

law a_tie_keeps_the_first_session:
  for +a: Nat
  for +x: Bool
  for +y: Bool
  {consider(Holding{a, x}, Holding{a, y}) == Holding{a, x} : Candidate}

def end(+outstanding: Bool, +winner: Candidate) -> Bool:
  match outstanding winner:
    case True{} _: False{}
    case False{} Holding{_, live}: live

law a_previous_ending_waits_for_release:
  for +winner: Candidate
  {end(True{}, winner) == False{} : Bool}

law only_a_live_winner_is_ended:
  for +amount: Nat
  for +live: Bool
  {end(False{}, Holding{amount, live}) == live : Bool}

# Only takes retire the FIFO prefix sampled at the start of a wait.
# Refills can change the holding, never the age of the bytes they add.
type Output is Data:
  Take{size: Nat}
  Append{size: Nat}

def left(trace: List<&2, Output>, old: Nat) -> Nat:
  match trace:
    case Nil{}: old
    case Take{size} <> rest: left(rest, Nat.sub(old, size))
    case Append{_} <> rest: left(rest, old)

def taken(trace: List<&2, Output>) -> Nat:
  match trace:
    case Nil{}: 0n
    case Take{size} <> rest: Nat.add(size, taken(rest))
    case Append{_} <> rest: taken(rest)

law only_the_original_prefix_can_remain:
  for +trace: List<&2, Output>
  for +old: Nat
  {left(trace, old) == Nat.sub(old, taken(trace)) : Nat}

# A refused wire buffer clears the sample for the rest of this wait.
law a_blocked_write_cannot_regain_weight:
  for +trace: List<&2, Output>
  {left(trace, 0n) == 0n : Nat}

# Compare a live alternative with the raw maximum, which leads by gap.
# Arithmetic here is exact. The Host saturates a score at u64 max, which
# can only turn a strict win over the raw maximum into a tie there.
def beats(+held: Nat, gap: Nat, +old: Nat, need: Nat) -> Bool:
  Bool.and(Nat.is_le(need, old), Nat.is_lt(Nat.add(held, gap), Nat.add(held, old)))

law the_prefix_must_cover_the_refusal_and_exceed_the_gap:
  for +held: Nat
  for +gap: Nat
  for +old: Nat
  for +need: Nat
  {beats(held, gap, old, need) == Bool.and(Nat.is_le(need, old), Nat.is_lt(gap, old)) : Bool}

# The prefix is part of the holding. If the gap is at least that holding,
# no amount of that session's output can displace the largest session.
law half_the_largest_or_less_never_wins:
  for +old: Nat
  for +other: Nat
  for +extra: Nat
  for +need: Nat
  {beats(Nat.add(old, other), Nat.add(Nat.add(old, other), extra), old, need) == False{} : Bool}

# Apply once to the Port and Peer, then to the Peer's tables and rows.
# The first comparison guards the subtraction in the Host and Peer.
law checking_the_floor_in_parts_preserves_admission:
  for +first: Nat
  for +rest: Nat
  for +floor: Nat
  {Bool.and(Nat.is_le(first, floor), Nat.is_le(rest, Nat.sub(floor, first))) == Nat.is_le(Nat.add(first, rest), floor) : Bool}

# Split the Host's operation ledger by origin. A deferred answer or
# withdrawal can also be parked in the Peer without a Host operation.
type Work is Data:
  Work{pending: Nat, replies: Nat, parked: Bool}

def work(+replies: Nat, started: Nat, parked: Bool) -> Work:
  Work{Nat.add(replies, started), replies, parked}

def protect(+w: Work) -> Bool:
  match w:
    case Work{pending, replies, _}: Nat.is_lt(replies, pending)

def quiet(+w: Work) -> Bool:
  match w:
    case Work{0n, _, parked}: Bool.not(parked)
    case Work{1n+_, _, _}: False{}

law only_the_hosts_own_work_can_spare_a_session:
  for +replies: Nat
  for +started: Nat
  for +parked: Bool
  {protect(work(replies, started, parked)) == Nat.is_lt(0n, started) : Bool}

law a_parked_call_is_not_quiet:
  for +replies: Nat
  for +started: Nat
  {quiet(work(replies, started, True{})) == False{} : Bool}

# A quiet session must leave a reserve after covering the shortage. The
# Host sets the reserve to max(need, floor), so it is always positive.
def spare(held: Nat, gap: Nat, +need: Nat, reserve: Nat) -> Bool:
  Bool.and(Nat.is_lt(gap, need), Nat.is_le(reserve, Nat.sub(held, need)))

law quiet_relief_pays_for_the_shortage_and_reserve:
  for +held: Nat
  for +gap: Nat
  for +need: Nat
  for +extra: Nat
  {spare(held, gap, need, 1n+extra) == Bool.and(Nat.is_lt(gap, need), Nat.is_le(Nat.add(need, 1n+extra), held)) : Bool}

# If the largest leads by at least the quiet holding, it cannot lose to it.
law a_quiet_session_at_half_or_less_never_wins:
  for +held: Nat
  for +more: Nat
  for +need: Nat
  for +extra: Nat
  {spare(held, Nat.add(held, more), need, 1n+extra) == False{} : Bool}

# During recovery, forgo less than both the remaining shortage and
# the bytes won back in this wait. A larger limit cannot earn progress.
def returning(start: Nat, now: Nat, need: Nat, gap: Nat) -> Bool:
  Nat.is_lt(gap, Nat.min(need, Nat.sub(start, now)))

law a_smaller_close_preserves_a_net_drop:
  for +start: Nat
  for +now: Nat
  for +need: Nat
  for +gap: Nat
  {returning(start, now, need, gap) == Bool.and(Nat.is_lt(gap, need), Nat.is_lt(Nat.add(now, gap), start)) : Bool}

# A release and a reading with room are separate events. The clock
# classifies elapsed time against the patience in effect at the reading.
type Recovery is Data:
  Fresh{}
  ClosingSession{}
  Unrelieved{}
  ClearSince{}
  Returning{}

type Sample is Data:
  Released{}
  Reading{refusing: Bool, elapsed: Bool}

def observe(+state: Recovery, +sample: Sample) -> Recovery:
  match state sample:
    case ClosingSession{} Released{}: Unrelieved{}
    case ClearSince{} Reading{_, True{}}: Fresh{}
    case ClearSince{} Reading{True{}, False{}}: Returning{}
    case Unrelieved{} Reading{False{}, _}: ClearSince{}
    case Returning{} Reading{False{}, _}: ClearSince{}
    case prior _: prior

def observe_all(samples: List<&2, Sample>, state: Recovery) -> Recovery:
  match samples:
    case Nil{}: state
    case sample <> rest: observe_all(rest, observe(state, sample))

def short(times: List<&2, Bool>) -> List<&2, Sample>:
  match times:
    case Nil{}: Nil{}
    case elapsed <> rest: Reading{True{}, elapsed} <> short(rest)

law continued_refusal_keeps_the_largest:
  for +times: List<&2, Bool>
  {observe_all(Released{} <> short(times), ClosingSession{}) == Unrelieved{} : Recovery}

law no_reading_before_release_buys_relief:
  for +refusing: Bool
  for +elapsed: Bool
  {observe(ClosingSession{}, Reading{refusing, elapsed}) == ClosingSession{} : Recovery}

law a_quick_return_after_relief_requires_a_net_drop:
  for +times: List<&2, Bool>
  for +elapsed: Bool
  {observe_all(short(times), observe_all([Released{}, Reading{False{}, elapsed}, Reading{True{}, False{}}], ClosingSession{})) == Returning{} : Recovery}

law a_full_clear_interval_restores_both_preferences:
  for +refusing: Bool
  for +elapsed: Bool
  {observe_all([Reading{False{}, elapsed}, Reading{refusing, True{}}], Returning{}) == Fresh{} : Recovery}
