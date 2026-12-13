import Base

# A tick represents one unit of elapsed write budget with no completed
# payload. Completion is reported by the stdin writer, never by stdout.
# Model one admitted batch at the front of the writer queue. If it fails,
# that writer closes, so later batches cannot report success either.
type Write is Data:
  Pending{remaining: Nat}
  Written{}
  Failed{}

type Observation is Data:
  Elapsed{}
  Complete{}
  Error{}

def pending(remaining: Nat) -> Write:
  match remaining:
    case 0n: Failed{}
    case 1n+rest: Pending{1n+rest}

def observe(state: Write, observation: Observation) -> Write:
  match state:
    case Pending{0n}: Failed{}
    case Pending{1n+rest}:
      match observation:
        case Elapsed{}: pending(rest)
        case Complete{}: Written{}
        case Error{}: Failed{}
    case Written{}: Written{}
    case Failed{}: Failed{}

def replay(+history: List<&2, Observation>, +state: Write) -> Write:
  match history:
    case []: state
    case event <> rest: replay(rest, observe(state, event))

def stall(+ticks: Nat, +state: Write) -> Write:
  match ticks:
    case 0n: state
    case 1n+rest: stall(rest, observe(state, Elapsed{}))

# The ordered slot is at the head. Written exposes its answer first;
# Failed drops that slot and makes the next queued event available.
type Head is Data:
  Waiting{}
  Answer{}
  Unconfirmed{}
  LaterEvent{}
  Empty{}

def head(state: Write, queued: Nat) -> Head:
  match state:
    case Pending{remaining}: Waiting{}
    case Written{}: Answer{}
    case Failed{}:
      match queued:
        case 0n: Empty{}
        case 1n+rest: LaterEvent{}

law confirmed_write_precedes_later_output:
  for +remaining: Nat
  for +queued: Nat
  {head(observe(Pending{1n+remaining}, Complete{}), queued) == Answer{} : Head}

law outstanding_write_hides_later_output:
  for +remaining: Nat
  for +queued: Nat
  {head(Pending{remaining}, queued) == Waiting{} : Head}

law stall_for_remaining_budget_closes_writer:
  for +remaining: Nat
  {stall(1n+remaining, Pending{1n+remaining}) == Failed{} : Write}

law expired_receipt_cannot_be_revived:
  for +history: List<&2, Observation>
  {replay(history, Failed{}) == Failed{} : Write}

law expiry_releases_queued_output:
  for +remaining: Nat
  for +queued: Nat
  {head(stall(1n+remaining, Pending{1n+remaining}), 1n+queued) == LaterEvent{} : Head}

# The untracked front owns no receipt. Its failure closes the writer and
# releases every pending answer slot in the tail, including slots that
# were unable to reach stdin behind it. The count abstracts other batches.
type Tail is Data:
  OpenTail{waiting: Nat}
  ClosedTail{refused: Nat}

def retire_untracked(front: Write, queued_receipts: Nat) -> Tail:
  match front:
    case Pending{remaining}: OpenTail{queued_receipts}
    case Written{}: OpenTail{queued_receipts}
    case Failed{}: ClosedTail{queued_receipts}

law blocked_untracked_front_releases_queued_answers:
  for +remaining: Nat
  for +queued_receipts: Nat
  {retire_untracked(stall(1n+remaining, Pending{1n+remaining}), queued_receipts) ==
    ClosedTail{queued_receipts} : Tail}

# An adapter may still hold a response when its receipt expires. Its owner
# must fence that process before releasing the answer slot. A receipt that
# explicitly confirms or rejects the write needs no such fence.
type AdapterReceipt is Data:
  Confirmed{}
  Rejected{}
  Missing{}

def adapter_head(receipt: AdapterReceipt, fenced: Bool) -> Head:
  match receipt:
    case Confirmed{}: Answer{}
    case Rejected{}: Unconfirmed{}
    case Missing{}:
      match fenced:
        case False{}: Waiting{}
        case True{}: Unconfirmed{}

def before_fence(receipt: AdapterReceipt) -> Head:
  match receipt:
    case Missing{}: Waiting{}
    case Confirmed{}: Answer{}
    case Rejected{}: Unconfirmed{}

def final_head(receipt: AdapterReceipt) -> Head:
  match receipt:
    case Confirmed{}: Answer{}
    case _: Unconfirmed{}

law fencing_settles_only_missing_receipts_and_never_manufactures_success:
  for +receipt: AdapterReceipt
  {[adapter_head(receipt,False{}),adapter_head(receipt,True{})] ==
    [before_fence(receipt),final_head(receipt)] : List<&2, Head>}
