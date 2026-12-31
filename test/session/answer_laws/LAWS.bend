import Base

# CapTP promise settlement. Naturals stand for opaque values and errors.
type Decision is Data:
  Fulfill{value: Nat}
  Break{reason: Nat}

type Phase is Data:
  Pending{}
  Settled{decision: Decision}

def settle(phase: Phase, decision: Decision) -> Phase:
  match phase:
    case Pending{}: Settled{decision}
    case Settled{first}: Settled{first}

def apply(+attempts: List<&2, Decision>, phase: Phase) -> Phase:
  match attempts:
    case Nil{}: phase
    case next <> rest: apply(rest, settle(phase, next))

law first_settlement_wins:
  for +later: List<&2, Decision>
  for +first: Decision
  {apply(first <> later, Pending{}) == Settled{first} : Phase}

# Compare identities at one wire position. Reopening advances the stamp
# strictly. Allocations at other positions can account for any skipped stamps.
def successor(retired: Nat, skipped: Nat) -> Nat:
  Nat.add(retired, 1n+skipped)

law retired_stamp_cannot_read_later_row:
  for +retired: Nat
  for +skipped: Nat
  {Nat.is_eq(retired, successor(retired, skipped)) == False{} : Bool}

# One live answer and one accepted notification now detached from the wire
# position. The notification retains its own stamp and its own settlement.
type Answers is Data:
  Answers{live: Phase, detached: Phase}

def settle_matching(live: Bool, detached: Bool, decision: Decision, answers: Answers) -> Answers:
  match live detached answers:
    case True{} _ Answers{current, prior}: Answers{settle(current, decision), prior}
    case False{} True{} Answers{current, prior}: Answers{current, settle(prior, decision)}
    case False{} False{} Answers{current, prior}: Answers{current, prior}

def settle_at(+target: Nat, live: Nat, detached: Nat, decision: Decision, answers: Answers) -> Answers:
  settle_matching(Nat.is_eq(target, live), Nat.is_eq(target, detached), decision, answers)

law settle_live:
  for +stamp: Nat
  for +detached: Nat
  for +decision: Decision
  for +live_phase: Phase
  for +detached_phase: Phase
  {settle_at(stamp, stamp, detached, decision, Answers{live_phase, detached_phase}) ==
   Answers{settle(live_phase, decision), detached_phase} : Answers}

law settle_detached:
  for +retired: Nat
  for +skipped: Nat
  for +decision: Decision
  for +live_phase: Phase
  for +detached_phase: Phase
  {settle_at(retired, successor(retired, skipped), retired, decision, Answers{live_phase, detached_phase}) ==
   Answers{live_phase, settle(detached_phase, decision)} : Answers}

# Position reuse gives no authority to a completion for any other stamp.
law an_expired_stamp_cannot_settle_either_incarnation:
  for +target: Nat
  for +live: Nat
  for +detached: Nat
  for +decision: Decision
  for +current: Phase
  for +prior: Phase
  for not_live: {Nat.is_eq(target, live) == False{} : Bool}
  for not_detached: {Nat.is_eq(target, detached) == False{} : Bool}
  {settle_at(target, live, detached, decision, Answers{current, prior}) == Answers{current, prior} : Answers}

# resolution_chain.follow walks captured answer targets. Each lookup is for
# the captured name. A detached payload with the exact stamp still counts as
# found. A different incarnation at that name must never supply the result.
# Model a finite walk up to the first pending or settled answer. The engine
# separately probes for cycles and owns storage and actual table lookups.
type Lookup is Data:
  Gone{}
  Found{captured: Nat, observed: Nat}

type Walk is Data:
  Reached{stamp: Nat, phase: Phase}
  Released{}
  ChainLimit{}

def check_link(valid: Bool, continuation: Walk) -> Walk:
  match valid:
    case True{}: continuation
    case False{}: Released{}

def follow(+links: List<&2, Lookup>, current: Nat, endpoint: Phase, budget: Nat) -> Walk:
  match links budget:
    case Nil{} _: Reached{current, endpoint}
    case _ <> _ 0n: ChainLimit{}
    case Gone{} <> _ 1n+_: Released{}
    case Found{wanted, +seen} <> rest 1n+left:
      check_link(Nat.is_eq(wanted, seen), follow(rest, seen, endpoint, left))

def matching(stamps: List<&2, Nat>, suffix: List<&2, Lookup>) -> List<&2, Lookup>:
  match stamps:
    case Nil{}: suffix
    case +stamp <> rest: Found{stamp, stamp} <> matching(rest, suffix)

def depth(stamps: List<&2, Nat>) -> Nat:
  match stamps:
    case Nil{}: 0n
    case _ <> rest: 1n+depth(rest)

def last_stamp(stamps: List<&2, Nat>, start: Nat) -> Nat:
  match stamps:
    case Nil{}: start
    case stamp <> rest: last_stamp(rest, stamp)

# Valid redirects spend one hop apiece. Subsequent work belongs to the
# final stamp, even when the last promise has not settled yet.
law live_redirects_transfer_the_remaining_walk:
  for +before: List<&2, Nat>
  for +after: List<&2, Lookup>
  for +start: Nat
  for +endpoint: Phase
  for +spare: Nat
  {follow(matching(before, after), start, endpoint, Nat.add(depth(before), spare)) ==
   follow(after, last_stamp(before, start), endpoint, spare) : Walk}

law a_live_route_reaches_its_exact_endpoint:
  for +route: List<&2, Nat>
  for +start: Nat
  for +endpoint: Phase
  for +spare: Nat
  {follow(matching(route, Nil{}), start, endpoint, Nat.add(depth(route), spare)) ==
   Reached{last_stamp(route, start), endpoint} : Walk}

type Loss is Data:
  Missing{}
  Reused{old: Nat, skipped: Nat}

def lost(loss: Loss) -> Lookup:
  match loss:
    case Missing{}: Gone{}
    case Reused{+old, skipped}: Found{old, successor(old, skipped)}

law a_missing_or_reused_target_blocks_every_suffix:
  for +before: List<&2, Nat>
  for +loss: Loss
  for +after: List<&2, Lookup>
  for +start: Nat
  for +endpoint: Phase
  for +spare: Nat
  {follow(matching(before, lost(loss) <> after), start, endpoint, Nat.add(depth(before), 1n+spare)) ==
   Released{} : Walk}

law an_exhausted_budget_prevents_any_further_redirect:
  for +before: List<&2, Nat>
  for +next: Lookup
  for +after: List<&2, Lookup>
  for +start: Nat
  for +endpoint: Phase
  {follow(matching(before, next <> after), start, endpoint, Nat.add(depth(before), 0n)) == ChainLimit{} : Walk}

# One projection in a collection that found a candidate. Incoming edges
# from live payloads can arrive on either side of its answer-table visit.
# A root is read in the table. Only a first discovery queues a later read.
type Mark is Data:
  Unseen{}
  Root{}
  Queued{}

def discover(mark: Mark, edges: Nat) -> Mark:
  match mark edges:
    case Unseen{} 1n+_: Queued{}
    case current _: current

def table_read(mark: Mark) -> Nat:
  match mark:
    case Root{}: 1n
    case _: 0n

def queue_read(mark: Mark) -> Nat:
  match mark:
    case Queued{}: 1n
    case _: 0n

def visit(+mark: Mark, later: Nat) -> Nat:
  Nat.add(table_read(mark), queue_read(discover(mark, later)))

law outside_ownership_keeps_one_visit_regardless_of_incoming_edges:
  for +before: Nat
  for +after: Nat
  {visit(discover(Root{}, before), after) == 1n : Nat}

law an_indirect_projection_is_visited_once_exactly_when_reached:
  for +before: Nat
  for +after: Nat
  {visit(discover(Unseen{}, before), after) == used(before, after) : Nat}

def used(before: Nat, after: Nat) -> Nat:
  match before after:
    case 0n 0n: 0n
    case _ _: 1n
