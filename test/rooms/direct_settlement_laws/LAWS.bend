import Base

# Managed Rooms direct settlement: effects::settle, Settlement::without_dead_line,
# and Work::advance's private settlement-status recovery. Naturals denote opaque
# scalar values, not machine arithmetic. Files includes every upload outcome.
# Unresolved is the durable receipt state, whether or not its executor runs.
# KnownAbsent, Unknown, and Refused are terminal outcomes and cannot become committed.
# A Posted result already has its confirmed author line id. Other results have
# no projection. Receipt retention/eviction and foreign reference restoration
# need implementation witnesses; this book models a retained exact receipt.
# Scratch mutations rejected every terminal overwrite, payload loss,
# redispatch, each authority bypass, and projection of live, absent, or
# unrelated results.
type Files is Data:
  NoFiles{}
  Uploaded{manifest: Nat, complete: Bool}

type Payload is Data:
  Payload{id: Nat, text: Nat, files: Files}

type Edge is Data:
  Live{}
  Dead{}
  Absent{}

type PostResult is Data:
  Posted{payload: Payload, edge: Edge}
  Other{opaque: Nat}

type Outcome is Data:
  Committed{result: PostResult}
  KnownAbsent{}
  Unknown{reason: Nat}
  Refused{reason: Nat}

type Receipt is Data:
  Unresolved{}
  Settled{outcome: Outcome}

# These cases classify the private root and the original held source/intent
# checks, independently of current public disclosure rights. Refusal is inert.
type Authority is Data:
  OriginalRoot{}
  WrongRoot{}
  WrongSource{}
  WrongIntent{}

def close(result: PostResult) -> PostResult:
  match result:
    case Posted{payload, Live{}}: Posted{payload, Dead{}}
    case other: other

# Only an unresolved confirmed post with a dead live-only line can be reshaped.
# The scalar outcome, including upload completion, survives without that edge.
def project(receipt: Receipt, candidate: PostResult) -> Receipt:
  match receipt candidate:
    case Unresolved{} Posted{payload, Dead{}}: Settled{Committed{Posted{payload, Absent{}}}}
    case original _: original

def recover(authority: Authority, receipt: Receipt, candidate: PostResult) -> Receipt:
  match authority:
    case OriginalRoot{}: project(receipt, candidate)
    case _: receipt

type Action is Data:
  CloseDirect{}
  LoseAck{}
  Recover{authority: Authority}

# Dispatch happened before this model starts. A receipt recovery owns no
# dispatch action: calls records any prior count, so no-redispatch is explicit.
type State is Data:
  State{receipt: Receipt, candidate: PostResult, acknowledged: Bool, calls: Nat}

def step(action: Action, +state: State) -> State:
  match action state:
    case CloseDirect{} State{receipt, candidate, ack, calls}:
      State{receipt, close(candidate), ack, calls}
    case LoseAck{} State{receipt, candidate, ack, calls}:
      State{receipt, candidate, False{}, calls}
    case Recover{authority} State{receipt, candidate, ack, calls}:
      State{recover(authority, receipt, candidate), candidate, ack, calls}

def run(+history: List<&2, Action>, state: State) -> State:
  match history:
    case Nil{}: state
    case action <> rest: run(rest, step(action, state))

def receipt(state: State) -> Receipt:
  match state:
    case State{value, _, _, _}: value

def calls(state: State) -> Nat:
  match state:
    case State{_, _, _, value}: value

law terminal_receipt_survives_every_history:
  for +history: List<&2, Action>
  for +original: Outcome
  for +candidate: PostResult
  for +ack: Bool
  for +dispatched: Nat
  {receipt(run(history, State{Settled{original}, candidate, ack, dispatched})) ==
   Settled{original} : Receipt}

law committed_receipt_survives_every_history:
  for +history: List<&2, Action>
  for +original: PostResult
  for +candidate: PostResult
  for +ack: Bool
  for +dispatched: Nat
  {receipt(run(history, State{Settled{Committed{original}}, candidate, ack, dispatched})) ==
   Settled{Committed{original}} : Receipt}

law recovery_never_redispatches:
  for +history: List<&2, Action>
  for +original: Receipt
  for +candidate: PostResult
  for +ack: Bool
  for +dispatched: Nat
  {calls(run(history, State{original, candidate, ack, dispatched})) == dispatched : Nat}

law terminal_unknown_survives_every_history:
  for +history: List<&2, Action>
  for +reason: Nat
  for +candidate: PostResult
  for +ack: Bool
  for +dispatched: Nat
  {receipt(run(history, State{Settled{Unknown{reason}}, candidate, ack, dispatched})) ==
   Settled{Unknown{reason}} : Receipt}

law terminal_refusal_survives_every_history:
  for +history: List<&2, Action>
  for +reason: Nat
  for +candidate: PostResult
  for +ack: Bool
  for +dispatched: Nat
  {receipt(run(history, State{Settled{Refused{reason}}, candidate, ack, dispatched})) ==
   Settled{Refused{reason}} : Receipt}

law unresolved_projection_preserves_payload:
  for +payload: Payload
  {recover(OriginalRoot{}, Unresolved{}, Posted{payload, Dead{}}) ==
   Settled{Committed{Posted{payload, Absent{}}}} : Receipt}

law live_line_is_not_projected:
  for +payload: Payload
  {project(Unresolved{}, Posted{payload, Live{}}) == Unresolved{} : Receipt}

law absent_line_is_not_projected:
  for +payload: Payload
  {project(Unresolved{}, Posted{payload, Absent{}}) == Unresolved{} : Receipt}

law unrelated_result_is_not_projected:
  for +opaque: Nat
  {project(Unresolved{}, Other{opaque}) == Unresolved{} : Receipt}

law wrong_root_is_refused:
  for +original: Receipt
  for +candidate: PostResult
  {recover(WrongRoot{}, original, candidate) == original : Receipt}

law wrong_source_is_refused:
  for +original: Receipt
  for +candidate: PostResult
  {recover(WrongSource{}, original, candidate) == original : Receipt}

law wrong_intent_is_refused:
  for +original: Receipt
  for +candidate: PostResult
  {recover(WrongIntent{}, original, candidate) == original : Receipt}
