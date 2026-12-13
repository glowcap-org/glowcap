import Base

# Observe one answer position across an arbitrary batch. Own is its
# release, Elsewhere targets a different valid row. Invalid anywhere
# rejects the transaction. Positions in this domain are positive.
type Item is Data:
  Own{}
  Elsewhere{}
  Invalid{}

type Row is Data:
  Absent{}
  Pipelined{incarnation: Nat}

type Attempt is Data:
  Refused{}
  PreparedBatch{after: Row}

def prepare(batch: List<&2, Item>, row: Row) -> Attempt:
  match batch row:
    case Nil{} current: PreparedBatch{current}
    case Invalid{} <> _ _: Refused{}
    case Own{} <> _ Absent{}: Refused{}
    case Own{} <> later Pipelined{_}: prepare(later,Absent{})
    case Elsewhere{} <> later current: prepare(later,current)

def publish(attempt: Attempt, original: Row) -> Row:
  match attempt:
    case Refused{}: original
    case PreparedBatch{after}: after

def unrelated(positions: List<&2, Nat>, +suffix: List<&2, Item>) -> List<&2, Item>:
  match positions:
    case Nil{}: suffix
    case _ <> rest: Elsewhere{} <> unrelated(rest,suffix)

law arbitrary_unrelated_releases_leave_the_observed_position_unchanged:
  for +others: List<&2, Nat>
  for +later: List<&2, Item>
  for +row: Row
  {prepare(unrelated(others,later),row) == prepare(later,row) : Attempt}

law exactly_one_release_makes_a_live_slot_reusable:
  for +before: List<&2, Nat>
  for +after: List<&2, Nat>
  for +stamp: Nat
  {prepare(unrelated(before,Own{} <> unrelated(after,Nil{})),Pipelined{stamp}) == PreparedBatch{Absent{}} : Attempt}

law a_second_release_regardless_of_distance_refuses_the_entire_batch:
  for +before: List<&2, Nat>
  for +between: List<&2, Nat>
  for +after: List<&2, Item>
  for +row: Row
  {prepare(unrelated(before,Own{} <> unrelated(between,Own{} <> after)),row) == Refused{} : Attempt}

law invalid_anywhere_preserves_the_original_incarnation:
  for +before: List<&2, Item>
  for +after: List<&2, Item>
  for +row: Row
  {publish(prepare(List.append(&2,Item,before,Invalid{} <> after),row),row) == row : Row}
