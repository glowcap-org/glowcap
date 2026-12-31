import Base
import ./LAWS.bend as W
import ./HISTORY.bend as H
import ./FINAL.bend as F
import ./LARGEST.bend as R

def last(+c: W.Mark, +rest: List<&2, W.Wait>, agrees: {W.search(H.marks(rest), False{}) == Nat.is_lt(0n, H.count(rest)) : Bool}) ->
    {W.search(W.out(c) <> H.marks(rest), False{}) == Nat.is_lt(0n, Nat.add(H.expired(c), H.count(rest))) : Bool}:
  match c:
    case W.Clear{}: agrees
    case W.Since{}: agrees
    case W.Through{}: {==}

def buffers(+b: W.Mark, +c: W.Mark, +rest: List<&2, W.Wait>, agrees: {W.search(H.marks(rest), False{}) == Nat.is_lt(0n, H.count(rest)) : Bool}) ->
    {W.search(W.either(W.out(b), W.out(c)) <> H.marks(rest), False{}) ==
     Nat.is_lt(0n, Nat.add(H.expired(b), Nat.add(H.expired(c), H.count(rest)))) : Bool}:
  match b:
    case W.Clear{}: last(c, rest, agrees)
    case W.Since{}: last(c, rest, agrees)
    case W.Through{}: {==}

def H.the_search_finds_exactly_the_nonzero_counts(slots):
  match slots:
    case Nil{}: {==}
    case W.Waits{W.Through{}, _, _} <> _: {==}
    case W.Waits{W.Clear{}, b, c} <> +rest: buffers(b, c, rest, H.the_search_finds_exactly_the_nonzero_counts(rest))
    case W.Waits{W.Since{}, b, c} <> +rest: buffers(b, c, rest, H.the_search_finds_exactly_the_nonzero_counts(rest))

def H.only_expired_output_needs_a_writer_turn(slots):
  match slots:
    case Nil{}: {==}
    case W.Waits{_, _, W.Clear{}} <> rest: H.only_expired_output_needs_a_writer_turn(rest)
    case W.Waits{_, _, W.Since{}} <> rest: H.only_expired_output_needs_a_writer_turn(rest)
    case W.Waits{_, _, W.Through{}} <> _: {==}

def counted(+found: Bool, +closing: Bool, +live: Bool, +slots: List<&2, W.Wait>) ->
    {H.settle(F.decide(found, W.EndedOne{}, closing, R.Holding{0n, live}), slots, closing) ==
     H.rule(found, closing, live, slots) : H.Transition}:
  match found closing live:
    case False{} True{} _: {==}
    case False{} False{} True{}: {==}
    case False{} False{} False{}: {==}
    case True{} True{} _: {==}
    case True{} False{} True{}: {==}
    case True{} False{} False{}: {==}

def verdict(+slots: List<&2, W.Wait>, +closing: Bool, +live: Bool) ->
    {H.drained(W.EndedOne{}, slots, closing, live) == H.adjudicate(slots, closing, live) : H.Transition}:
  %H.the_search_finds_exactly_the_nonzero_counts(slots) : {
    H.drained(W.EndedOne{}, slots, closing, live) == H.rule(_, closing, live, slots) : H.Transition}
  counted(W.search(H.marks(slots), False{}), closing, live, slots)

def draining(+clear: Bool, +phase: W.Ending, +offered: Bool, +slots: List<&2, W.Wait>, +closing: Bool, +live: Bool) ->
    {H.drain(clear, slots, phase, closing, offered, live) ==
     H.resolve(clear, phase, offered, slots, closing, live) : H.Transition}:
  match clear:
    case False{}: {==}
    case True{}:
      match phase offered:
        case W.NoEnding{} _: {==}
        case W.EndOwed{} True{}: {==}
        case W.EndOwed{} False{}: verdict(slots, closing, live)
        case W.EndOffered{} _: verdict(slots, closing, live)
        case W.Writing{} True{}: {==}
        case W.Writing{} False{}: {==}
        case W.Delivered{} _: {==}
        case W.WriterTurn{} _: {==}

def phase(+writing: Bool, +slots: List<&2, W.Wait>, +closing: Bool) ->
    {H.boundary(True{}, writing, slots, closing) == H.quiet(slots, H.expired_phase(writing), closing) : H.Transition}:
  match writing:
    case True{}: {==}
    case False{}: {==}

def measuring(+due: Bool, +slots: List<&2, W.Wait>, +closing: Bool) ->
    {H.boundary(due, H.writer(slots), slots, closing) == H.tick(due, slots, closing) : H.Transition}:
  match due:
    case False{}: {==}
    case True{}:
      %H.only_expired_output_needs_a_writer_turn(slots) : {
        H.boundary(True{}, H.writer(slots), slots, closing) == H.quiet(slots, H.expired_phase(_), closing) : H.Transition}
      phase(H.writer(slots), slots, closing)

def H.every_step_reports_the_reference_decision(host, event):
  match host event:
    case H.Host{_, _, _} H.Change{_, _}: {==}
    case H.Host{_, _, _} H.Relief{}: {==}
    case H.Host{+slots, W.NoEnding{}, closing} H.Boundary{}:
      %H.the_search_finds_exactly_the_nonzero_counts(slots) : {
        H.measure(slots, W.NoEnding{}, closing) == H.tick(_, slots, closing) : H.Transition}
      measuring(W.search(H.marks(slots), False{}), slots, closing)
    case H.Host{_, W.EndOffered{}, _} H.Boundary{}: {==}
    case H.Host{_, W.EndOwed{}, _} H.Boundary{}: {==}
    case H.Host{_, W.Writing{}, _} H.Boundary{}: {==}
    case H.Host{_, W.Delivered{}, _} H.Boundary{}: {==}
    case H.Host{_, W.WriterTurn{}, _} H.Boundary{}: {==}
    case H.Host{_, _, _} H.WriterClock{_}: {==}
    case H.Host{slots, phase, closing} H.Drain{queue, offered, live}:
      draining(W.only_dials(queue), phase, offered, slots, closing, live)
    case H.Host{_, _, _} H.Release{_}: {==}

def H.every_prefix_agrees_with_the_reference(events, host):
  match events:
    case Nil{}: {==}
    case +event <> +rest:
      %H.every_step_reports_the_reference_decision(host, event) : {
        H.outputs(event <> rest, host) == H.signal(_) <> H.predictions(rest, H.next_host(H.reference(host, event))) : List<&2, H.Signal>}
      %H.every_step_reports_the_reference_decision(host, event) : {
        H.outputs(event <> rest, host) == H.signal(H.step(host, event)) <> H.predictions(rest, H.next_host(_)) : List<&2, H.Signal>}
      %H.every_prefix_agrees_with_the_reference(rest, H.next_host(H.step(host, event))) : {
        H.outputs(event <> rest, host) == H.signal(H.step(host, event)) <> _ : List<&2, H.Signal>}
      {==}

# A close is the only drain result that can change ownership.
def accounted(+closing: Bool, +move: H.Transition) -> Type:
  {H.post(H.signal(move), H.Balanced{closing}) == H.book(H.next_host(move)) : H.Ledger}

def issued(+found: Bool, +closing: Bool, +live: Bool, +slots: List<&2, W.Wait>) ->
    accounted(closing, H.settle(F.decide(found, W.EndedOne{}, closing, R.Holding{0n, live}), slots, closing)):
  match found closing live:
    case False{} _ _: {==}
    case True{} True{} _: {==}
    case True{} False{} False{}: {==}
    case True{} False{} True{}: {==}

def drain_balance(+clear: Bool, +phase: W.Ending, +offered: Bool, +slots: List<&2, W.Wait>, +closing: Bool, +live: Bool) ->
    accounted(closing, H.drain(clear, slots, phase, closing, offered, live)):
  match clear:
    case False{}: {==}
    case True{}:
      match phase offered:
        case W.NoEnding{} _: {==}
        case W.EndOwed{} True{}: {==}
        case W.EndOwed{} False{}: issued(W.search(H.marks(slots), False{}), closing, live, slots)
        case W.EndOffered{} _: issued(W.search(H.marks(slots), False{}), closing, live, slots)
        case W.Writing{} True{}: {==}
        case W.Writing{} False{}: {==}
        case W.Delivered{} _: {==}
        case W.WriterTurn{} _: {==}

def clock_balance(+due: Bool, +writing: Bool, slots: List<&2, W.Wait>, +closing: Bool) ->
    accounted(closing, H.boundary(due, writing, slots, closing)):
  match due writing:
    case False{} _: {==}
    case True{} True{}: {==}
    case True{} False{}: {==}

def H.every_transition_accounts_for_its_close(host, event):
  match host event:
    case H.Host{_, _, _} H.Change{_, _}: {==}
    case H.Host{_, _, _} H.Relief{}: {==}
    case H.Host{+slots, W.NoEnding{}, closing} H.Boundary{}:
      clock_balance(W.search(H.marks(slots), False{}), H.writer(slots), slots, closing)
    case H.Host{_, W.EndOffered{}, _} H.Boundary{}: {==}
    case H.Host{_, W.EndOwed{}, _} H.Boundary{}: {==}
    case H.Host{_, W.Writing{}, _} H.Boundary{}: {==}
    case H.Host{_, W.Delivered{}, _} H.Boundary{}: {==}
    case H.Host{_, W.WriterTurn{}, _} H.Boundary{}: {==}
    case H.Host{_, _, _} H.WriterClock{_}: {==}
    case H.Host{slots, phase, closing} H.Drain{queue, offered, live}:
      drain_balance(W.only_dials(queue), phase, offered, slots, closing, live)
    case H.Host{_, _, True{}} H.Release{True{}}: {==}
    case H.Host{_, _, True{}} H.Release{False{}}: {==}
    case H.Host{_, _, False{}} H.Release{_}: {==}

def H.closes_and_releases_balance_after_every_history(events, host):
  match events:
    case Nil{}: {==}
    case +event <> +rest:
      %H.closes_and_releases_balance_after_every_history(rest, H.next_host(H.step(host, event))) : {
        H.audit(H.outputs(event <> rest, host), H.book(host)) == _ : H.Ledger}
      %H.every_transition_accounts_for_its_close(host, event) : {
        H.audit(H.outputs(event <> rest, host), H.book(host)) ==
        H.audit(H.outputs(rest, H.next_host(H.step(host, event))), _) : H.Ledger}
      {==}

def H.an_invalid_prefix_cannot_be_repaired(effects):
  match effects:
    case Nil{}: {==}
    case H.Silent{} <> rest: H.an_invalid_prefix_cannot_be_repaired(rest)
    case H.Issued{} <> rest: H.an_invalid_prefix_cannot_be_repaired(rest)
    case H.Returned{} <> rest: H.an_invalid_prefix_cannot_be_repaired(rest)

def H.an_unrelated_release_is_invisible(host):
  match host:
    case H.Host{_, _, True{}}: {==}
    case H.Host{_, _, False{}}: {==}

def H.a_matching_release_settles_the_outstanding_close(slots, phase): {==}

def H.updates_to_distinct_slots_commute(slots, i, gap, x, y):
  match slots i:
    case Nil{} _: {==}
    case _ <> _ 0n: {==}
    case wait <> +rest 1n+n:
      %H.updates_to_distinct_slots_commute(rest, n, gap, x, y) : {
        H.edit(H.edit(wait <> rest, 1n+n, x), Nat.add(1n+n, 1n+gap), y) == wait <> _ : List<&2, W.Wait>}
      {==}

def H.stopping_a_slot_erases_its_previous_update(slots, i, x):
  match slots i:
    case Nil{} _: {==}
    case W.Waits{_, _, _} <> _ 0n: {==}
    case wait <> +rest 1n+n:
      %H.stopping_a_slot_erases_its_previous_update(rest, n, x) : {
        H.edit(H.edit(wait <> rest, 1n+n, x), 1n+n, H.Stop{}) == wait <> _ : List<&2, W.Wait>}
      {==}

def unchanged(+n: Nat) -> {Nat.is_le(n, n) == True{} : Bool}:
  match n:
    case 0n: {==}
    case 1n+i: unchanged(i)

def zero(+close: Bool, +slots: List<&2, W.Wait>, +closing: Bool, +limit: Nat) ->
    {Nat.is_le(H.remaining(H.next_host(H.settle(close, slots, closing))), limit) == True{} : Bool}:
  match close limit:
    case False{} 0n: {==}
    case False{} 1n+_: {==}
    case True{} 0n: {==}
    case True{} 1n+_: {==}

def drain_work(+phase: W.Ending, +clear: Bool, +slots: List<&2, W.Wait>, +closing: Bool, +offered: Bool, +live: Bool) ->
    {Nat.is_le(H.remaining(H.next_host(H.drain(clear, slots, phase, closing, offered, live))),
               H.opportunity(phase, clear, offered)) == True{} : Bool}:
  match phase clear offered:
    case W.NoEnding{} False{} _: {==}
    case W.NoEnding{} True{} _: {==}
    case W.EndOwed{} False{} _: {==}
    case W.EndOwed{} True{} True{}: {==}
    case W.EndOwed{} True{} False{}:
      zero(F.decide(W.search(H.marks(slots), False{}), W.EndedOne{}, closing, R.Holding{0n, live}), slots, closing, 1n)
    case W.EndOffered{} False{} _: {==}
    case W.EndOffered{} True{} _:
      zero(F.decide(W.search(H.marks(slots), False{}), W.EndedOne{}, closing, R.Holding{0n, live}), slots, closing, 0n)
    case W.Writing{} False{} _: {==}
    case W.Writing{} True{} False{}: {==}
    case W.Writing{} True{} True{}: {==}
    case W.WriterTurn{} False{} _: {==}
    case W.WriterTurn{} True{} _: {==}
    case W.Delivered{} False{} _: {==}
    case W.Delivered{} True{} _: {==}

def initial(+due: Bool, +writing: Bool, slots: List<&2, W.Wait>, closing: Bool) ->
    {Nat.is_le(H.remaining(H.next_host(H.boundary(due, writing, slots, closing))), 4n) == True{} : Bool}:
  match due writing:
    case False{} _: {==}
    case True{} True{}: {==}
    case True{} False{}: {==}

def H.every_eligible_turn_reduces_the_work_left(event, slots, phase, closing):
  match event:
    case H.Relief{}: {==}
    case H.Change{_, _}: unchanged(H.rank(phase))
    case H.Release{matches}:
      match matches closing:
        case True{} True{}: unchanged(H.rank(phase))
        case False{} True{}: unchanged(H.rank(phase))
        case _ False{}: unchanged(H.rank(phase))
    case H.Drain{queue, offered, live}: drain_work(phase, W.only_dials(queue), slots, closing, offered, live)
    case H.Boundary{}:
      match phase:
        case W.NoEnding{}: initial(W.search(H.marks(slots), False{}), H.writer(slots), slots, closing)
        case W.EndOffered{}: {==}
        case W.EndOwed{}: {==}
        case W.Writing{}: {==}
        case W.Delivered{}: {==}
        case W.WriterTurn{}: {==}
    case H.WriterClock{elapsed}:
      match elapsed phase:
        case _ W.NoEnding{}: {==}
        case _ W.EndOffered{}: {==}
        case _ W.EndOwed{}: {==}
        case _ W.Writing{}: {==}
        case _ W.Delivered{}: {==}
        case True{} W.WriterTurn{}: {==}
        case False{} W.WriterTurn{}: {==}

def H.a_continuously_refused_cause_can_reach_a_close(cause):
  match cause:
    case W.Input{}: {==}
    case W.Reads{}: {==}
    case W.Writes{}: {==}
