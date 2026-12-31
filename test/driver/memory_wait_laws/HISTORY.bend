import Base
import ./LAWS.bend as W
import ./LARGEST.bend as R
import ./FINAL.bend as F

# A projection of the Host on pressure closes. A slot is a live wait
# or clear. Start with any finite capacity. Stop clears a slot before
# reuse. Slot numbers identify the resolved session, not wire handles.
# The driver supplies due clock readings, the winner's liveness and
# release identity. Retirement (including the winner's) is a Stop.
# Drain models a take. A peek does not spend a writer turn.
# No event can inject a measured mark or demand a close directly.
type Local is Data:
  Refusal{cause: W.Cause}
  Success{cause: W.Cause}
  Read{}
  Stop{}

def happening(+change: Local) -> W.Happening:
  match change:
    case Refusal{cause}: W.Refused{cause}
    case Success{cause}: W.Ended{cause}
    case Read{}: W.FrameRead{}
    case Stop{}: W.Stopped{}

def edit(slots: List<&2, W.Wait>, index: Nat, change: Local) -> List<&2, W.Wait>:
  match slots index:
    case Nil{} _: Nil{}
    case wait <> rest 0n: W.step(wait, happening(change)) <> rest
    case wait <> rest 1n+i: wait <> edit(rest, i, change)

def each(slots: List<&2, W.Wait>, +event: W.Happening) -> List<&2, W.Wait>:
  match slots:
    case Nil{}: Nil{}
    case wait <> rest: W.step(wait, event) <> each(rest, event)

def marks(slots: List<&2, W.Wait>) -> List<&2, Bool>:
  match slots:
    case Nil{}: Nil{}
    case wait <> rest: W.due(wait) <> marks(rest)

def writer(slots: List<&2, W.Wait>) -> Bool:
  match slots:
    case Nil{}: False{}
    case wait <> rest: W.either(W.out(W.mark_of(wait, W.Writes{})), writer(rest))

# Idle, pending and measuring all owe no close. Boundary is either
# the start of measurement or expiry of the current patience. The
# first mark becomes measured only after the expiry check.
type Host is Data:
  Host{slots: List<&2, W.Wait>, phase: W.Ending, closing: Bool}

type Stimulus is Data:
  Change{index: Nat, change: Local}
  Relief{}
  Boundary{}
  WriterClock{elapsed: Bool}
  Drain{queue: List<&2, W.Queued>, offered: Bool, live: Bool}
  Release{matches: Bool}

type Signal is Data:
  Silent{}
  Issued{}
  Returned{}

type Transition is Data:
  Transition{host: Host, signal: Signal}

def next_host(+move: Transition) -> Host:
  match move:
    case Transition{host, _}: host

def signal(+move: Transition) -> Signal:
  match move:
    case Transition{_, effect}: effect

def quiet(slots: List<&2, W.Wait>, phase: W.Ending, closing: Bool) -> Transition:
  Transition{Host{slots, phase, closing}, Silent{}}

def boundary(+due: Bool, +writing: Bool, slots: List<&2, W.Wait>, closing: Bool) -> Transition:
  match due:
    case False{}: quiet(each(slots, W.Measured{}), W.NoEnding{}, closing)
    case True{}:
      match writing:
        case True{}: quiet(slots, W.Writing{}, closing)
        case False{}: quiet(slots, W.EndOwed{}, closing)

def measure(+slots: List<&2, W.Wait>, +phase: W.Ending, closing: Bool) -> Transition:
  match phase:
    case W.NoEnding{}: boundary(W.search(marks(slots), False{}), writer(slots), slots, closing)
    case _: quiet(slots, phase, closing)

def settle(+close: Bool, slots: List<&2, W.Wait>, closing: Bool) -> Transition:
  match close:
    case True{}: Transition{Host{each(slots, W.Restarted{}), W.NoEnding{}, True{}}, Issued{}}
    case False{}: quiet(each(slots, W.Restarted{}), W.NoEnding{}, closing)

# The offer and its result are separate. Changes between drains can
# clear a cause, retire a session, or leave a newer cause waiting.
def drained(+action: W.Drained, +slots: List<&2, W.Wait>, +closing: Bool, live: Bool) -> Transition:
  match action:
    case W.Kept{phase}: quiet(slots, phase, closing)
    case W.EndedOne{}:
      settle(F.decide(W.search(marks(slots), False{}), action, closing, R.Holding{0n, live}), slots, closing)

# A queued effect takes priority even over offering input. The result
# of the queue check is the only fact the drain needs about the queue.
def drain(+clear: Bool, slots: List<&2, W.Wait>, +phase: W.Ending, closing: Bool, +offered: Bool, live: Bool) -> Transition:
  match clear:
    case False{}: quiet(slots, phase, closing)
    case True{}:
      match phase offered:
        case W.Writing{} True{}: quiet(slots, phase, closing)
        case _ _: drained(W.drain(phase, offered, Nil{}), slots, closing, live)

def release(slots: List<&2, W.Wait>, phase: W.Ending, +closing: Bool, +matches: Bool) -> Transition:
  match closing matches:
    case True{} True{}: Transition{Host{slots, phase, False{}}, Returned{}}
    case _ _: quiet(slots, phase, closing)

def step(+host: Host, +event: Stimulus) -> Transition:
  match host event:
    case Host{slots, phase, closing} Change{index, change}: quiet(edit(slots, index, change), phase, closing)
    case Host{slots, _, closing} Relief{}: quiet(each(slots, W.Stopped{}), W.NoEnding{}, closing)
    case Host{slots, phase, closing} Boundary{}: measure(slots, phase, closing)
    case Host{slots, phase, closing} WriterClock{elapsed}: quiet(slots, W.writer_time(phase, elapsed), closing)
    case Host{slots, phase, closing} Drain{queue, offered, live}: drain(W.only_dials(queue), slots, phase, closing, offered, live)
    case Host{slots, phase, closing} Release{matches}: release(slots, phase, closing, matches)

def run(events: List<&2, Stimulus>, host: Host) -> Host:
  match events:
    case Nil{}: host
    case event <> rest: run(rest, next_host(step(host, event)))

# Independent reference: count every expired cause, including multiple
# causes on one session. No scan cursor or short circuit.
def expired(+mark: W.Mark) -> Nat:
  match mark:
    case W.Through{}: 1n
    case _: 0n

def count(slots: List<&2, W.Wait>) -> Nat:
  match slots:
    case Nil{}: 0n
    case W.Waits{a, b, c} <> rest: Nat.add(expired(a), Nat.add(expired(b), Nat.add(expired(c), count(rest))))

def writers(slots: List<&2, W.Wait>) -> Nat:
  match slots:
    case Nil{}: 0n
    case W.Waits{_, _, c} <> rest: Nat.add(expired(c), writers(rest))

law only_expired_output_needs_a_writer_turn:
  for +slots: List<&2, W.Wait>
  {writer(slots) == Nat.is_lt(0n, writers(slots)) : Bool}

# The reference owns its own phase and table. The two share mark edits,
# the writer clock, dial classification and release matching.
# At a decision point the only reasons to withhold a close are zero
# remaining expiries, no live winner, or an earlier outstanding close.
def rule(+some: Bool, +closing: Bool, +live: Bool, slots: List<&2, W.Wait>) -> Transition:
  match some closing live:
    case True{} False{} True{}: Transition{Host{each(slots, W.Restarted{}), W.NoEnding{}, True{}}, Issued{}}
    case _ _ _: quiet(each(slots, W.Restarted{}), W.NoEnding{}, closing)

def adjudicate(+slots: List<&2, W.Wait>, closing: Bool, live: Bool) -> Transition:
  rule(Nat.is_lt(0n, count(slots)), closing, live, slots)

def resolve(+clear: Bool, +phase: W.Ending, +offered: Bool, slots: List<&2, W.Wait>, closing: Bool, live: Bool) -> Transition:
  match clear:
    case False{}: quiet(slots, phase, closing)
    case True{}:
      match phase offered:
        case W.EndOwed{} False{}: adjudicate(slots, closing, live)
        case W.EndOwed{} True{}: quiet(slots, W.EndOffered{}, closing)
        case W.EndOffered{} _: adjudicate(slots, closing, live)
        case W.Writing{} False{}: quiet(slots, W.Delivered{}, closing)
        case _ _: quiet(slots, phase, closing)

def expired_phase(+writing: Bool) -> W.Ending:
  match writing:
    case True{}: W.Writing{}
    case False{}: W.EndOwed{}

def tick(+some: Bool, +slots: List<&2, W.Wait>, closing: Bool) -> Transition:
  match some:
    case True{}: quiet(slots, expired_phase(Nat.is_lt(0n, writers(slots))), closing)
    case False{}: quiet(each(slots, W.Measured{}), W.NoEnding{}, closing)

def at_boundary(+phase: W.Ending, +slots: List<&2, W.Wait>, closing: Bool) -> Transition:
  match phase:
    case W.NoEnding{}: tick(Nat.is_lt(0n, count(slots)), slots, closing)
    case _: quiet(slots, phase, closing)

def reference(+host: Host, +event: Stimulus) -> Transition:
  match host event:
    case Host{slots, phase, closing} Change{index, change}: quiet(edit(slots, index, change), phase, closing)
    case Host{slots, _, closing} Relief{}: quiet(each(slots, W.Stopped{}), W.NoEnding{}, closing)
    case Host{slots, phase, closing} Boundary{}: at_boundary(phase, slots, closing)
    case Host{slots, phase, closing} WriterClock{elapsed}: quiet(slots, W.writer_time(phase, elapsed), closing)
    case Host{slots, phase, closing} Drain{queue, offered, live}: resolve(W.only_dials(queue), phase, offered, slots, closing, live)
    case Host{slots, phase, closing} Release{matches}: release(slots, phase, closing, matches)

law the_search_finds_exactly_the_nonzero_counts:
  for +slots: List<&2, W.Wait>
  {W.search(marks(slots), False{}) == Nat.is_lt(0n, count(slots)) : Bool}

law every_step_reports_the_reference_decision:
  for +host: Host
  for +event: Stimulus
  {step(host, event) == reference(host, event) : Transition}

# Equality at every position, including intermediate closes and
# releases that would be invisible in the final state alone.
def outputs(events: List<&2, Stimulus>, +host: Host) -> List<&2, Signal>:
  match events:
    case Nil{}: Nil{}
    case +event <> rest:
      +move = step(host, event)
      signal(move) <> outputs(rest, next_host(move))

def predictions(events: List<&2, Stimulus>, +host: Host) -> List<&2, Signal>:
  match events:
    case Nil{}: Nil{}
    case +event <> rest:
      +move = reference(host, event)
      signal(move) <> predictions(rest, next_host(move))

law every_prefix_agrees_with_the_reference:
  for +events: List<&2, Stimulus>
  for +host: Host
  {outputs(events, host) == predictions(events, host) : List<&2, Signal>}

# Reconstruct outstanding ownership from effects alone, independently
# of the Host. A second close or an unmatched return poisons the whole
# history. No later event can repair an earlier violation.
type Ledger is Data:
  Balanced{outstanding: Bool}
  Broken{}

def post(+effect: Signal, +ledger: Ledger) -> Ledger:
  match effect ledger:
    case Silent{} _: ledger
    case Issued{} Balanced{False{}}: Balanced{True{}}
    case Returned{} Balanced{True{}}: Balanced{False{}}
    case _ _: Broken{}

def audit(effects: List<&2, Signal>, ledger: Ledger) -> Ledger:
  match effects:
    case Nil{}: ledger
    case effect <> rest: audit(rest, post(effect, ledger))

def book(+host: Host) -> Ledger:
  match host:
    case Host{_, _, closing}: Balanced{closing}

law every_transition_accounts_for_its_close:
  for +host: Host
  for +event: Stimulus
  {post(signal(step(host, event)), book(host)) == book(next_host(step(host, event))) : Ledger}

law closes_and_releases_balance_after_every_history:
  for +events: List<&2, Stimulus>
  for +host: Host
  {audit(outputs(events, host), book(host)) == book(run(events, host)) : Ledger}

law an_invalid_prefix_cannot_be_repaired:
  for +effects: List<&2, Signal>
  {audit(effects, Broken{}) == Broken{} : Ledger}

# A release can settle only the close it names. A clock or another
# drain may intervene before the right release arrives.
law an_unrelated_release_is_invisible:
  for +host: Host
  {step(host, Release{False{}}) == Transition{host, Silent{}} : Transition}

law a_matching_release_settles_the_outstanding_close:
  for +slots: List<&2, W.Wait>
  for +phase: W.Ending
  {step(Host{slots, phase, True{}}, Release{True{}}) == Transition{Host{slots, phase, False{}}, Returned{}} : Transition}

# The driver can deliver callbacks in either order on distinct slots.
# The second index is strictly greater, even when gap is zero.
law updates_to_distinct_slots_commute:
  for +slots: List<&2, W.Wait>
  for +i: Nat
  for +gap: Nat
  for +x: Local
  for +y: Local
  {edit(edit(slots, i, x), Nat.add(i, 1n+gap), y) ==
   edit(edit(slots, Nat.add(i, 1n+gap), y), i, x) : List<&2, W.Wait>}

law stopping_a_slot_erases_its_previous_update:
  for +slots: List<&2, W.Wait>
  for +i: Nat
  for +x: Local
  {edit(edit(slots, i, x), i, Stop{}) == edit(slots, i, Stop{}) : List<&2, W.Wait>}

law a_decision_retires_every_expired_cause:
  for +slots: List<&2, W.Wait>
  {W.search(marks(each(slots, W.Restarted{})), False{}) == False{} : Bool}

# Count opportunities to finish, not elapsed time or callbacks. A read
# can still take its last offer. A writer must get its batch, start its
# turn, spend the interval and drain. An unrelated callback cannot add
# to this budget. Only a new measurement boundary can start another end.
def rank(+phase: W.Ending) -> Nat:
  match phase:
    case W.NoEnding{}: 0n
    case W.EndOffered{}: 1n
    case W.EndOwed{}: 2n
    case W.WriterTurn{}: 2n
    case W.Delivered{}: 3n
    case W.Writing{}: 4n

def remaining(+host: Host) -> Nat:
  match host:
    case Host{_, phase, _}: rank(phase)

def opportunity(+phase: W.Ending, +clear: Bool, +offered: Bool) -> Nat:
  match phase clear offered:
    case W.EndOwed{} True{} _: 1n
    case W.EndOffered{} True{} _: 0n
    case W.Writing{} True{} False{}: 3n
    case _ _ _: rank(phase)

def budget(+event: Stimulus, +phase: W.Ending) -> Nat:
  match event:
    case Relief{}: 0n
    case Boundary{}:
      match phase:
        case W.NoEnding{}: 4n
        case _: rank(phase)
    case WriterClock{elapsed}:
      match elapsed phase:
        case _ W.Delivered{}: 2n
        case True{} W.WriterTurn{}: 1n
        case _ _: rank(phase)
    case Drain{queue, offered, _}: opportunity(phase, W.only_dials(queue), offered)
    case _: rank(phase)

law every_eligible_turn_reduces_the_work_left:
  for +event: Stimulus
  for +slots: List<&2, W.Wait>
  for +phase: W.Ending
  for +closing: Bool
  {Nat.is_le(remaining(next_host(step(Host{slots, phase, closing}, event))), budget(event, phase)) == True{} : Bool}

# Exhibit a decision from a clear table for each cause. The two
# boundaries start and expire the measurement. A repeated refusal
# between them cannot rebuild the budget.
def incident(+cause: W.Cause) -> List<&2, Stimulus>:
  [Change{0n, Refusal{cause}}, Boundary{}, Change{0n, Refusal{cause}}, Boundary{},
   Drain{Nil{}, True{}, True{}}, Drain{Nil{}, False{}, True{}},
   WriterClock{False{}}, WriterClock{True{}}, Drain{Nil{}, False{}, True{}}]

law a_continuously_refused_cause_can_reach_a_close:
  for +cause: W.Cause
  {run(incident(cause), Host{[W.Waits{W.Clear{}, W.Clear{}, W.Clear{}}], W.NoEnding{}, False{}}) ==
   Host{[W.Waits{W.Clear{}, W.Clear{}, W.Clear{}}], W.NoEnding{}, True{}} : Host}
