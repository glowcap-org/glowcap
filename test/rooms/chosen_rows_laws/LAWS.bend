import Base

# What became of one ticked row. A room can go and leave cleanup behind,
# which stops the run as a failure does.
type Outcome is Data:
  Went{}
  Kept{}
  Failed{}
  Unfinished{}

def stops(row: Outcome) -> Bool:
  match row:
    case Went{}: False{}
    case Kept{}: False{}
    case Failed{}: True{}
    case Unfinished{}: True{}

def count(rows: List<&2, Outcome>) -> Nat:
  match rows:
    case Nil{}: 0n
    case _ <> rest: 1n+count(rest)

# The directory's receipt: how many rows went, how many it did not get
# through, and whether it gives no reason.
def went(rows: List<&2, Outcome>) -> Nat:
  match rows:
    case Nil{}: 0n
    case Went{} <> rest: 1n+went(rest)
    case Kept{} <> rest: went(rest)
    case Failed{} <> _: 0n
    case Unfinished{} <> _: 1n

def left(rows: List<&2, Outcome>) -> Nat:
  match rows:
    case Nil{}: 0n
    case Went{} <> rest: left(rest)
    case Kept{} <> rest: left(rest)
    case Failed{} <> rest: 1n+count(rest)
    case Unfinished{} <> rest: count(rest)

def silent(rows: List<&2, Outcome>) -> Bool:
  match rows:
    case Nil{}: True{}
    case Went{} <> rest: silent(rest)
    case Kept{} <> _: False{}
    case Failed{} <> _: False{}
    case Unfinished{} <> _: False{}

# The rows it tried, in order, and the ones among them that stayed.
def acted(rows: List<&2, Outcome>) -> List<&2, Outcome>:
  match rows:
    case Nil{}: Nil{}
    case Went{} <> rest: Went{} <> acted(rest)
    case Kept{} <> rest: Kept{} <> acted(rest)
    case Failed{} <> _: Failed{} <> Nil{}
    case Unfinished{} <> _: Unfinished{} <> Nil{}

def kept(rows: List<&2, Outcome>) -> Nat:
  match rows:
    case Nil{}: 0n
    case Went{} <> rest: kept(rest)
    case Kept{} <> rest: 1n+kept(rest)
    case Failed{} <> _: 0n
    case Unfinished{} <> _: 0n

# What the page makes of a receipt for `asked` rows: whether it could be
# true, and whether the run ends there.
def possible(+gone: Nat, untried: Nat, quiet: Bool, +asked: Nat) -> Bool:
  match quiet:
    case True{}: Bool.and(Nat.is_le(Nat.add(gone, untried), asked), Nat.is_eq(gone, asked))
    case False{}: Nat.is_le(Nat.add(gone, untried), asked)

def ends(gone: Nat, untried: Nat, quiet: Bool, asked: Nat) -> Bool:
  Bool.or(Nat.is_lt(0n, untried), Bool.and(Bool.not(quiet), Nat.is_eq(gone, asked)))

def blocked(+rows: List<&2, Outcome>) -> Bool:
  ends(went(rows), left(rows), silent(rows), count(rows))

# Only a room can go and leave cleanup behind, so rooms travel alone and the
# other rows travel together.
type Plain is Data:
  Goes{}
  Stays{}
  Fails{}

def outcome(row: Plain) -> Outcome:
  match row:
    case Goes{}: Went{}
    case Stays{}: Kept{}
    case Fails{}: Failed{}

def outcomes(rows: List<&2, Plain>) -> List<&2, Outcome>:
  match rows:
    case Nil{}: Nil{}
    case row <> rest: outcome(row) <> outcomes(rest)

type Batch is Data:
  Alone{room: Outcome}
  Together{rows: List<&2, Plain>}

def asked(batch: Batch) -> List<&2, Outcome>:
  match batch:
    case Alone{room}: room <> Nil{}
    case Together{rows}: outcomes(rows)

def after(over: Bool, tried: List<&2, Outcome>, later: List<&2, Outcome>) -> List<&2, Outcome>:
  match over:
    case True{}: tried
    case False{}: List.append(&2, Outcome, tried, later)

def run(batches: List<&2, Batch>) -> List<&2, Outcome>:
  match batches:
    case Nil{}: Nil{}
    case +batch <> rest: after(blocked(asked(batch)), acted(asked(batch)), run(rest))

def chosen(batches: List<&2, Batch>) -> List<&2, Outcome>:
  match batches:
    case Nil{}: Nil{}
    case batch <> rest: List.append(&2, Outcome, asked(batch), chosen(rest))

law every_ticked_row_is_counted_once:
  for +rows: List<&2, Outcome>
  {Nat.add(went(rows), Nat.add(kept(rows), left(rows))) == count(rows) : Nat}

law the_page_believes_every_receipt_the_directory_can_give:
  for +rows: List<&2, Outcome>
  {possible(went(rows), left(rows), silent(rows), count(rows)) == True{} : Bool}

# Splitting the ticked rows into batches changes neither which rows are tried
# nor where the run stops.
law any_batches_try_the_rows_one_batch_would:
  for +batches: List<&2, Batch>
  {run(batches) == acted(chosen(batches)) : List<&2, Outcome>}

law nothing_is_tried_after_a_stop:
  for +before: List<&2, Outcome>
  for +row: Outcome
  for +rest: List<&2, Outcome>
  for stop: {stops(row) == True{} : Bool}
  {acted(List.append(&2, Outcome, before, row <> rest)) ==
    acted(List.append(&2, Outcome, before, row <> Nil{})) : List<&2, Outcome>}

law a_room_sent_with_others_could_hide_its_unfinished_cleanup:
  {[blocked([Kept{}, Unfinished{}]), blocked([Unfinished{}])] == [False{}, True{}] : List<&2, Bool>}
