import Base

# Rooms bot request policy, owned by runner/thread/waiting.rs. Times are
# normalized at the decision instant: hard = max(deadline - now, 0), and
# left = max(absence_deadline - now, 0). The Rust absence deadline is the
# question opening or new absence observation plus 60 seconds. Naturals exclude
# clock overflow;
# native Instant arithmetic and scalar-query freshness need witnesses.
# Grace is present only for a question with a known absence. Approvals,
# online/unknown presence, and an unavailable confirmation use NoGrace.
type Grace is Data:
  NoGrace{}
  Away{left: Nat, stamp: Nat}

type Presence is Data:
  Unknown{}
  Online{}
  Offline{stamp: Nat}

type Request is Data:
  Open{hard: Nat, grace: Grace}
  Terminal{}

type Decision is Data:
  Keep{}
  Decline{}

def confirmed(equal: Bool) -> Decision:
  match equal:
    case True{}: Decline{}
    case False{}: Keep{}

# Fresh is the answer from the original room seat, not a cached hint.
# A positive hard remainder also establishes now < hard; at an eligible
# early check left = 0 establishes away <= now < hard, hence away < hard.
def decide(request: Request, fresh: Presence) -> Decision:
  match request:
    case Terminal{}: Keep{}
    case Open{0n, _}: Decline{}
    case Open{1n+_, NoGrace{}}: Keep{}
    case Open{1n+_, Away{1n+_, _}}: Keep{}
    case Open{1n+_, Away{0n, stamp}}:
      match fresh:
        case Unknown{}: Keep{}
        case Online{}: Keep{}
        case Offline{stamp_read}: confirmed(Nat.is_eq(stamp, stamp_read))

law hard_wait_dominates_grace:
  for +grace: Grace
  for +fresh: Presence
  {decide(Open{0n, grace}, fresh) == Decline{} : Decision}

law before_grace_no_confirmation_shortens:
  for +hard: Nat
  for +left: Nat
  for +stamp: Nat
  for +fresh: Presence
  {decide(Open{1n+hard, Away{1n+left, stamp}}, fresh) == Keep{} : Decision}

law without_absence_only_hard_wait_declines:
  for +hard: Nat
  for +fresh: Presence
  {decide(Open{1n+hard, NoGrace{}}, fresh) == Keep{} : Decision}

law matching_fresh_absence_shortens:
  for +hard: Nat
  for +stamp: Nat
  {decide(Open{1n+hard, Away{0n, stamp}}, Offline{stamp}) == Decline{} : Decision}

law online_confirmation_keeps_waiting:
  for +hard: Nat
  for +stamp: Nat
  {decide(Open{1n+hard, Away{0n, stamp}}, Online{}) == Keep{} : Decision}

law unknown_confirmation_keeps_waiting:
  for +hard: Nat
  for +stamp: Nat
  {decide(Open{1n+hard, Away{0n, stamp}}, Unknown{}) == Keep{} : Decision}

law later_absence_is_not_the_confirmed_absence:
  for +hard: Nat
  for +stamp: Nat
  for +gap: Nat
  {decide(Open{1n+hard, Away{0n, stamp}}, Offline{Nat.add(stamp, 1n+gap)}) == Keep{} : Decision}

law earlier_absence_is_not_the_confirmed_absence:
  for +hard: Nat
  for +stamp: Nat
  for +gap: Nat
  {decide(Open{1n+hard, Away{0n, Nat.add(stamp, 1n+gap)}}, Offline{stamp}) == Keep{} : Decision}

# The terminal state represents removal by answer, settlement, or decline.
# Later callbacks and duplicate timer wakes cannot issue another decline.
def count(decision: Decision, later: Nat) -> Nat:
  match decision:
    case Keep{}: later
    case Decline{}: 1n

def declines(+schedule: List<&2, Presence>, request: Request) -> Nat:
  match schedule request:
    case Nil{} _: 0n
    case fresh <> rest Terminal{}: 0n
    case fresh <> rest Open{+hard, +grace}:
      count(decide(Open{hard, grace}, fresh), declines(rest, Open{hard, grace}))

law terminal_schedules_never_decline_again:
  for +schedule: List<&2, Presence>
  {declines(schedule, Terminal{}) == 0n : Nat}

law hard_expiry_declines_once_for_any_suffix:
  for +schedule: List<&2, Presence>
  for +grace: Grace
  for +fresh: Presence
  {declines(fresh <> schedule, Open{0n, grace}) == 1n : Nat}

# Lanes retain their busy head through harness execution and delivery.
# Sending Command::Answer alone is not settlement. Ack here means the
# harness finished AND delivery settled, so engine Step::Finished releases
# the lane. This is conditional progress, not an assumption of agent liveness.
def pending_after_head(head: Nat, suffix: List<&2, Nat>, ack: Bool) -> List<&2, Nat>:
  match ack:
    case False{}: head <> suffix
    case True{}: suffix

law unacknowledged_decline_cannot_skip_the_head:
  for +head: Nat
  for +suffix: List<&2, Nat>
  {pending_after_head(head, suffix, False{}) == head <> suffix : List<&2, Nat>}

law settled_head_exposes_the_entire_suffix:
  for +head: Nat
  for +next: Nat
  for +suffix: List<&2, Nat>
  {pending_after_head(head, next <> suffix, True{}) == next <> suffix : List<&2, Nat>}
