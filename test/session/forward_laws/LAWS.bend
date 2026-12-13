import Base

# Model.md, Promise. CapTP Specification.md, Promises and op:deliver.
# One causal queue. The resolver of its current promise can transfer the
# queue to another promise, including one already holding older deliveries.
# Trace inputs are admitted deliveries and resolution observations, in local
# arrival order. No order is assumed between unrelated queues on the network.
# Each occurrence owns a send or a call with an answer to settle.
type Message is Data:
  Send{line: Nat}
  Call{line: Nat, answer: Nat}

type Failure is Data:
  Broken{reason: Nat}
  NonReference{}
  Disconnected{}

type Destination is Data:
  Object{target: Nat}
  Failed{cause: Failure}

# A pending queue owns no output. A terminal queue is a cumulative ledger
# of occurrences delivered or failed at its destination. There is no pending
# copy. IDs are opaque and a resolver claim is consumed by the runtime.
type Pipeline is Data:
  Waiting{promise: Nat, held: List<&2, Message>}
  Finished{destination: Destination, ledger: List<&2, Message>}

type Action is Data:
  Receive{batch: List<&2, Message>}
  Redirect{promise: Nat, prior: List<&2, Message>}
  Resolve{destination: Destination}

def join(earlier: List<&2, Message>, later: List<&2, Message>) -> List<&2, Message>:
  List.append(&2, Message, earlier, later)

def step(event: Action, state: Pipeline) -> Pipeline:
  match event state:
    case Receive{batch} Waiting{key, held}: Waiting{key, join(held, batch)}
    case Receive{batch} Finished{destination, ledger}: Finished{destination, join(ledger, batch)}
    case Redirect{next, prior} Waiting{_, held}: Waiting{next, join(prior, held)}
    case Resolve{destination} Waiting{_, held}: Finished{destination, held}
    case _ terminal: terminal

def run(trace: List<&2, Action>, state: Pipeline) -> Pipeline:
  match trace:
    case Nil{}: state
    case event <> rest: run(rest, step(event, state))

def accounts(state: Pipeline) -> List<&2, Message>:
  match state:
    case Waiting{_, held}: held
    case Finished{_, ledger}: ledger

# Independent accounting. A redirect contributes already waiting messages
# until the first terminal resolution. Later arrivals still count, but later
# resolution attempts cannot import any more queues.
def arrivals(trace: List<&2, Action>, before: List<&2, Message>) -> List<&2, Message>:
  match trace:
    case Nil{}: before
    case Receive{batch} <> rest: arrivals(rest, join(before, batch))
    case _ <> rest: arrivals(rest, before)

def admitted(trace: List<&2, Action>, before: List<&2, Message>) -> List<&2, Message>:
  match trace:
    case Nil{}: before
    case Receive{batch} <> rest: admitted(rest, join(before, batch))
    case Redirect{_, prior} <> rest: admitted(rest, join(prior, before))
    case Resolve{_} <> rest: arrivals(rest, before)

law processing_in_segments_keeps_the_same_state:
  for +prefix: List<&2, Action>
  for +suffix: List<&2, Action>
  for +state: Pipeline
  {run(List.append(&2, Action, prefix, suffix), state) ==
    run(suffix, run(prefix, state)) : Pipeline}

law the_first_destination_owns_all_later_deliveries_without_replay:
  for +trace: List<&2, Action>
  for +destination: Destination
  for +before: List<&2, Message>
  {run(trace, Finished{destination, before}) ==
    Finished{destination, arrivals(trace, before)} : Pipeline}

law arbitrary_chains_account_for_each_occurrence_once_in_order:
  for +trace: List<&2, Action>
  for +promise: Nat
  for +held: List<&2, Message>
  {accounts(run(trace, Waiting{promise, held})) == admitted(trace, held) : List<&2, Message>}

law redirect_places_transferred_work_after_prior_and_before_later_arrivals:
  for +from: Nat
  for +to: Nat
  for +prior: List<&2, Message>
  for +held: List<&2, Message>
  for +later: List<&2, Message>
  {step(Receive{later}, step(Redirect{to, prior}, Waiting{from, held})) ==
   Waiting{to, join(prior, join(held, later))} : Pipeline}

law resolution_drains_the_entire_queue_to_one_destination:
  for +promise: Nat
  for +held: List<&2, Message>
  for +destination: Destination
  {step(Resolve{destination}, Waiting{promise, held}) == Finished{destination, held} : Pipeline}

# At a failed destination, only a call has a dependent result to break.
# Route identities, resolver lifetime, wire serialization and atomic adoption
# of resources remain implementation concerns.
type Effect is Data:
  Invoke{target: Nat, message: Message}
  Undeliverable{line: Nat}
  BreakAnswer{answer: Nat, cause: Failure}

def dispatch(destination: Destination, message: Message) -> Effect:
  match destination message:
    case Object{target} work: Invoke{target, work}
    case Failed{_} Send{line}: Undeliverable{line}
    case Failed{cause} Call{_, answer}: BreakAnswer{answer, cause}

law only_an_object_receives_a_delivery:
  for +target: Nat
  for +work: Message
  {dispatch(Object{target}, work) == Invoke{target, work} : Effect}

law all_failure_modes_break_the_dependent_answer_without_dispatch:
  for +cause: Failure
  for +line: Nat
  for +answer: Nat
  {[dispatch(Failed{cause}, Send{line}), dispatch(Failed{cause}, Call{line, answer})] ==
    [Undeliverable{line}, BreakAnswer{answer, cause}] : List<&2, Effect>}

law a_single_arrival_appears_after_all_work_already_held:
  for +promise: Nat
  for +held: List<&2, Message>
  for +message: Message
  {step(Receive{[message]}, Waiting{promise, held}) ==
   Waiting{promise, List.append(&2, Message, held, [message])} : Pipeline}

# Determine the final owner independently of the messages. A finite prefix
# without a resolution still belongs to the last promise on the route.
type Owner is Data:
  HeldBy{promise: Nat}
  DrainedTo{destination: Destination}

def owner(state: Pipeline) -> Owner:
  match state:
    case Waiting{promise, _}: HeldBy{promise}
    case Finished{destination, _}: DrainedTo{destination}

def final_owner(trace: List<&2, Action>, promise: Nat) -> Owner:
  match trace:
    case Nil{}: HeldBy{promise}
    case Receive{_} <> rest: final_owner(rest, promise)
    case Redirect{next, _} <> rest: final_owner(rest, next)
    case Resolve{destination} <> _: DrainedTo{destination}

law only_the_first_terminal_resolution_can_release_work:
  for +trace: List<&2, Action>
  for +promise: Nat
  for +held: List<&2, Message>
  {owner(run(trace, Waiting{promise, held})) == final_owner(trace, promise) : Owner}

def effects(+destination: Destination, messages: List<&2, Message>) -> List<&2, Effect>:
  match messages:
    case Nil{}: Nil{}
    case m <> rest: dispatch(destination, m) <> effects(destination, rest)

def report(who: Owner, messages: List<&2, Message>) -> List<&2, Effect>:
  match who:
    case HeldBy{_}: Nil{}
    case DrainedTo{destination}: effects(destination, messages)

def cumulative(+state: Pipeline) -> List<&2, Effect>:
  report(owner(state), accounts(state))

law all_effects_follow_the_first_terminal_resolution_in_causal_order:
  for +trace: List<&2, Action>
  for +promise: Nat
  for +held: List<&2, Message>
  {cumulative(run(trace, Waiting{promise, held})) ==
    report(final_owner(trace, promise), admitted(trace, held)) : List<&2, Effect>}

law a_pending_promise_has_no_effects:
  for +promise: Nat
  for +held: List<&2, Message>
  {cumulative(Waiting{promise, held}) == Nil{} : List<&2, Effect>}

law draining_concatenated_queues_performs_each_segment_in_order:
  for +before: List<&2, Message>
  for +after: List<&2, Message>
  for +destination: Destination
  {cumulative(Finished{destination, join(before, after)}) ==
    List.append(&2, Effect, effects(destination, before), effects(destination, after)) : List<&2, Effect>}

law one_terminal_occurrence_has_exactly_one_effect:
  for +destination: Destination
  for +message: Message
  {cumulative(Finished{destination, [message]}) == [dispatch(destination, message)] : List<&2, Effect>}

# The cumulative effect ledger is append-only. Extending a completed run
# contributes exactly the effects of new arrivals at the original destination.
law a_finished_prefix_is_neither_replayed_nor_replaced:
  for +trace: List<&2, Action>
  for +destination: Destination
  for +before: List<&2, Message>
  {cumulative(run(trace, Finished{destination, before})) ==
    List.append(&2, Effect, effects(destination, before),
      effects(destination, arrivals(trace, Nil{}))) : List<&2, Effect>}
