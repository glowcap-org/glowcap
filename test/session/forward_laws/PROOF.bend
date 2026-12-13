import Base
import ./LAWS.bend as L

def L.processing_in_segments_keeps_the_same_state(prefix, suffix, state):
  match prefix:
    case Nil{}: {==}
    case event <> rest:
      L.processing_in_segments_keeps_the_same_state(rest, suffix, L.step(event, state))

def L.the_first_destination_owns_all_later_deliveries_without_replay(trace, destination, before):
  match trace:
    case Nil{}: {==}
    case L.Receive{batch} <> rest:
      L.the_first_destination_owns_all_later_deliveries_without_replay(rest, destination, L.join(before, batch))
    case L.Redirect{_, _} <> rest:
      L.the_first_destination_owns_all_later_deliveries_without_replay(rest, destination, before)
    case L.Resolve{_} <> rest:
      L.the_first_destination_owns_all_later_deliveries_without_replay(rest, destination, before)

def L.arbitrary_chains_account_for_each_occurrence_once_in_order(trace, promise, held):
  match trace:
    case Nil{}: {==}
    case L.Receive{batch} <> rest:
      L.arbitrary_chains_account_for_each_occurrence_once_in_order(rest, promise, L.join(held, batch))
    case L.Redirect{next, prior} <> rest:
      L.arbitrary_chains_account_for_each_occurrence_once_in_order(rest, next, L.join(prior, held))
    case L.Resolve{destination} <> rest:
      Equal.cong(L.Pipeline, List<&2, L.Message>, state => L.accounts(state),
        L.run(rest, L.Finished{destination, held}), L.Finished{destination, L.arrivals(rest, held)},
        L.the_first_destination_owns_all_later_deliveries_without_replay(rest, destination, held))

law associativity:
  for +a: List<&2, L.Message>
  for +b: List<&2, L.Message>
  for +c: List<&2, L.Message>
  {L.join(L.join(a, b), c) == L.join(a, L.join(b, c)) : List<&2, L.Message>}

def associativity(a, b, c):
  match a:
    case Nil{}: {==}
    case m <> rest:
      %associativity(rest, b, c) : {m <> L.join(L.join(rest, b), c) == m <> _ : List<&2, L.Message>}
      {==}

def L.redirect_places_transferred_work_after_prior_and_before_later_arrivals(from, to, prior, held, later):
  Equal.cong(List<&2, L.Message>, L.Pipeline, queue => L.Waiting{to, queue},
    L.join(L.join(prior, held), later), L.join(prior, L.join(held, later)),
    associativity(prior, held, later))

def L.resolution_drains_the_entire_queue_to_one_destination(promise, held, destination): {==}

def L.only_an_object_receives_a_delivery(target, work): {==}

def L.all_failure_modes_break_the_dependent_answer_without_dispatch(cause, line, answer): {==}

def L.a_single_arrival_appears_after_all_work_already_held(promise, held, message): {==}

def L.only_the_first_terminal_resolution_can_release_work(trace, promise, held):
  match trace:
    case Nil{}: {==}
    case L.Receive{batch} <> rest:
      L.only_the_first_terminal_resolution_can_release_work(rest, promise, L.join(held, batch))
    case L.Redirect{next, prior} <> rest:
      L.only_the_first_terminal_resolution_can_release_work(rest, next, L.join(prior, held))
    case L.Resolve{destination} <> rest:
      Equal.cong(L.Pipeline, L.Owner, state => L.owner(state),
        L.run(rest, L.Finished{destination, held}), L.Finished{destination, L.arrivals(rest, held)},
        L.the_first_destination_owns_all_later_deliveries_without_replay(rest, destination, held))

def L.all_effects_follow_the_first_terminal_resolution_in_causal_order(trace, promise, held):
  +end = L.run(trace, L.Waiting{promise, held})
  %L.only_the_first_terminal_resolution_can_release_work(trace, promise, held) : {
    L.report(L.owner(end), L.accounts(end)) ==
    L.report(_, L.admitted(trace, held)) : List<&2, L.Effect>}
  %L.arbitrary_chains_account_for_each_occurrence_once_in_order(trace, promise, held) : {
    L.report(L.owner(end), L.accounts(end)) ==
    L.report(L.owner(end), _) : List<&2, L.Effect>}
  {==}

def L.a_pending_promise_has_no_effects(promise, held): {==}

def L.draining_concatenated_queues_performs_each_segment_in_order(before, after, destination):
  match before:
    case Nil{}: {==}
    case message <> rest:
      %L.draining_concatenated_queues_performs_each_segment_in_order(rest, after, destination) : {
        L.dispatch(destination, message) <> L.effects(destination, L.join(rest, after)) ==
        L.dispatch(destination, message) <> _ : List<&2, L.Effect>}
      {==}

def L.one_terminal_occurrence_has_exactly_one_effect(destination, message): {==}

law earlier_arrivals_stay_first:
  for +trace: List<&2, L.Action>
  for +a: List<&2, L.Message>
  for +b: List<&2, L.Message>
  {L.arrivals(trace, L.join(a, b)) == L.join(a, L.arrivals(trace, b)) : List<&2, L.Message>}

def earlier_arrivals_stay_first(trace, a, b):
  match trace:
    case Nil{}: {==}
    case L.Redirect{_, _} <> rest: earlier_arrivals_stay_first(rest, a, b)
    case L.Resolve{_} <> rest: earlier_arrivals_stay_first(rest, a, b)
    case L.Receive{batch} <> rest:
      Equal.trans(List<&2, L.Message>,
        L.arrivals(rest, L.join(L.join(a, b), batch)), L.arrivals(rest, L.join(a, L.join(b, batch))),
        L.join(a, L.arrivals(rest, L.join(b, batch))),
        Equal.cong(List<&2, L.Message>, List<&2, L.Message>, queued => L.arrivals(rest, queued),
          L.join(L.join(a, b), batch), L.join(a, L.join(b, batch)), associativity(a, b, batch)),
        earlier_arrivals_stay_first(rest, a, L.join(b, batch)))

def join_empty(+messages: List<&2, L.Message>) -> {messages == L.join(messages, Nil{}) : List<&2, L.Message>}:
  match messages:
    case Nil{}: {==}
    case m <> rest:
      %join_empty(rest) : {m <> rest == m <> _ : List<&2, L.Message>}
      {==}

law separate_new_arrivals:
  for +trace: List<&2, L.Action>
  for +before: List<&2, L.Message>
  {L.arrivals(trace, before) == L.join(before, L.arrivals(trace, Nil{})) : List<&2, L.Message>}

def separate_new_arrivals(trace, before):
  Equal.trans(List<&2, L.Message>, L.arrivals(trace, before),
    L.arrivals(trace, L.join(before, Nil{})), L.join(before, L.arrivals(trace, Nil{})),
    Equal.cong(List<&2, L.Message>, List<&2, L.Message>, q => L.arrivals(trace, q),
      before, L.join(before, Nil{}), join_empty(before)),
    earlier_arrivals_stay_first(trace, before, Nil{}))

def L.a_finished_prefix_is_neither_replayed_nor_replaced(trace, destination, before):
  +additional = L.arrivals(trace, Nil{})
  +original = L.effects(destination, before)
  +next = L.effects(destination, additional)
  +combined = List.append(&2, L.Effect, original, next)
  Equal.trans(List<&2, L.Effect>,
    L.cumulative(L.run(trace, L.Finished{destination, before})),
    L.effects(destination, L.arrivals(trace, before)), combined,
    Equal.cong(L.Pipeline, List<&2, L.Effect>, state => L.cumulative(state),
      L.run(trace, L.Finished{destination, before}), L.Finished{destination, L.arrivals(trace, before)},
      L.the_first_destination_owns_all_later_deliveries_without_replay(trace, destination, before)),
    Equal.trans(List<&2, L.Effect>, L.effects(destination, L.arrivals(trace, before)),
      L.effects(destination, L.join(before, additional)), combined,
      Equal.cong(List<&2, L.Message>, List<&2, L.Effect>, messages => L.effects(destination, messages),
        L.arrivals(trace, before), L.join(before, additional), separate_new_arrivals(trace, before)),
      L.draining_concatenated_queues_performs_each_segment_in_order(before, additional, destination)))
