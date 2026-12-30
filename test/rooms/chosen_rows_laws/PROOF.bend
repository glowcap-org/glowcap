import Base
import ./LAWS.bend as L

law add_after:
  for +a: Nat
  for +b: Nat
  {Nat.add(a, 1n+b) == 1n+Nat.add(a, b) : Nat}

def add_after(a, b):
  match a:
    case 0n: {==}
    case 1n+n: Equal.cong(Nat, Nat, x => 1n+x, Nat.add(n, 1n+b), 1n+Nat.add(n, b), add_after(n, b))

def L.every_ticked_row_is_counted_once(rows):
  match rows:
    case Nil{}: {==}
    case L.Went{} <> +rest:
      Equal.cong(Nat, Nat, x => 1n+x,
        Nat.add(L.went(rest), Nat.add(L.kept(rest), L.left(rest))), L.count(rest),
        L.every_ticked_row_is_counted_once(rest))
    case L.Kept{} <> +rest:
      Equal.trans(Nat,
        Nat.add(L.went(rest), 1n+Nat.add(L.kept(rest), L.left(rest))),
        1n+Nat.add(L.went(rest), Nat.add(L.kept(rest), L.left(rest))),
        1n+L.count(rest),
        add_after(L.went(rest), Nat.add(L.kept(rest), L.left(rest))),
        Equal.cong(Nat, Nat, x => 1n+x,
          Nat.add(L.went(rest), Nat.add(L.kept(rest), L.left(rest))), L.count(rest),
          L.every_ticked_row_is_counted_once(rest)))
    case L.Failed{} <> _: {==}
    case L.Unfinished{} <> _: {==}

law fits_itself:
  for +a: Nat
  {Nat.is_le(a, a) == True{} : Bool}

def fits_itself(a):
  match a:
    case 0n: {==}
    case 1n+n: fits_itself(n)

law fits_one_more:
  for +a: Nat
  for +b: Nat
  for fits: {Nat.is_le(a, b) == True{} : Bool}
  {Nat.is_le(a, 1n+b) == True{} : Bool}

def fits_one_more(a, b, fits):
  match a b:
    case 0n _: {==}
    case 1n+x 0n: Equal.cong(Bool, Bool, y => Bool.or(y, Nat.is_le(x, 0n)), False{}, True{}, fits)
    case 1n+x 1n+y: fits_one_more(x, y, fits)

law counts_fit:
  for +rows: List<&2, L.Outcome>
  {Nat.is_le(Nat.add(L.went(rows), L.left(rows)), L.count(rows)) == True{} : Bool}

def counts_fit(rows):
  match rows:
    case Nil{}: {==}
    case L.Went{} <> rest: counts_fit(rest)
    case L.Kept{} <> +rest:
      fits_one_more(Nat.add(L.went(rest), L.left(rest)), L.count(rest), counts_fit(rest))
    case L.Failed{} <> rest: fits_itself(L.count(rest))
    case L.Unfinished{} <> rest: fits_itself(L.count(rest))

law silence_means_all_went:
  for +rows: List<&2, L.Outcome>
  {Bool.or(Bool.not(L.silent(rows)), Nat.is_eq(L.went(rows), L.count(rows))) == True{} : Bool}

def silence_means_all_went(rows):
  match rows:
    case Nil{}: {==}
    case L.Went{} <> rest: silence_means_all_went(rest)
    case L.Kept{} <> _: {==}
    case L.Failed{} <> _: {==}
    case L.Unfinished{} <> _: {==}

law a_receipt_that_fits_is_possible:
  for +quiet: Bool
  for +gone: Nat
  for +untried: Nat
  for +asked: Nat
  for fits: {Nat.is_le(Nat.add(gone, untried), asked) == True{} : Bool}
  for exact: {Bool.or(Bool.not(quiet), Nat.is_eq(gone, asked)) == True{} : Bool}
  {L.possible(gone, untried, quiet, asked) == True{} : Bool}

def a_receipt_that_fits_is_possible(quiet, gone, untried, asked, fits, exact):
  match quiet:
    case True{}:
      Equal.trans(Bool,
        Bool.and(Nat.is_le(Nat.add(gone, untried), asked), Nat.is_eq(gone, asked)),
        Bool.and(True{}, Nat.is_eq(gone, asked)), True{},
        Equal.cong(Bool, Bool, x => Bool.and(x, Nat.is_eq(gone, asked)),
          Nat.is_le(Nat.add(gone, untried), asked), True{}, fits),
        exact)
    case False{}: fits

def L.the_page_believes_every_receipt_the_directory_can_give(rows):
  a_receipt_that_fits_is_possible(L.silent(rows), L.went(rows), L.left(rows), L.count(rows),
    counts_fit(rows), silence_means_all_went(rows))

def stopped(rows: List<&2, L.Outcome>) -> Bool:
  match rows:
    case Nil{}: False{}
    case row <> rest: Bool.or(L.stops(row), stopped(rest))

law untried_rows_mean_a_stop:
  for +rows: List<&2, L.Plain>
  {Nat.is_lt(0n, L.left(L.outcomes(rows))) == stopped(L.outcomes(rows)) : Bool}

def untried_rows_mean_a_stop(rows):
  match rows:
    case Nil{}: {==}
    case L.Goes{} <> rest: untried_rows_mean_a_stop(rest)
    case L.Stays{} <> rest: untried_rows_mean_a_stop(rest)
    case L.Fails{} <> _: {==}

law nothing_fits:
  for +b: Nat
  {Nat.is_le(0n, b) == True{} : Bool}

def nothing_fits(b):
  match b:
    case 0n: {==}
    case 1n+_: {==}

law no_more_go_than_were_asked:
  for +rows: List<&2, L.Outcome>
  {Nat.is_le(L.went(rows), L.count(rows)) == True{} : Bool}

def no_more_go_than_were_asked(rows):
  match rows:
    case Nil{}: {==}
    case L.Went{} <> rest: no_more_go_than_were_asked(rest)
    case L.Kept{} <> +rest: fits_one_more(L.went(rest), L.count(rest), no_more_go_than_were_asked(rest))
    case L.Failed{} <> _: {==}
    case L.Unfinished{} <> rest: nothing_fits(L.count(rest))

law one_that_stayed_is_missing:
  for +a: Nat
  for +b: Nat
  for fits: {Nat.is_le(a, b) == True{} : Bool}
  {Nat.is_eq(a, 1n+b) == False{} : Bool}

def one_that_stayed_is_missing(a, b, fits):
  match a b:
    case 0n _: {==}
    case 1n+x 0n: Equal.cong(Bool, Bool, y => Bool.and(Bool.not(y), Nat.is_eq(x, 0n)), False{}, True{}, fits)
    case 1n+x 1n+y: one_that_stayed_is_missing(x, y, fits)

law a_reason_beside_plain_rows_means_one_stayed:
  for +rows: List<&2, L.Plain>
  {Bool.and(Bool.not(L.silent(L.outcomes(rows))),
    Nat.is_eq(L.went(L.outcomes(rows)), L.count(L.outcomes(rows)))) == False{} : Bool}

def a_reason_beside_plain_rows_means_one_stayed(rows):
  match rows:
    case Nil{}: {==}
    case L.Goes{} <> rest: a_reason_beside_plain_rows_means_one_stayed(rest)
    case L.Stays{} <> +rest:
      one_that_stayed_is_missing(L.went(L.outcomes(rest)), L.count(L.outcomes(rest)),
        no_more_go_than_were_asked(L.outcomes(rest)))
    case L.Fails{} <> _: {==}

law or_nothing:
  for +x: Bool
  {Bool.or(x, False{}) == x : Bool}

def or_nothing(x):
  match x:
    case True{}: {==}
    case False{}: {==}

law the_page_stops_where_the_directory_did:
  for +batch: L.Batch
  {L.blocked(L.asked(batch)) == stopped(L.asked(batch)) : Bool}

def the_page_stops_where_the_directory_did(batch):
  match batch:
    case L.Alone{L.Went{}}: {==}
    case L.Alone{L.Kept{}}: {==}
    case L.Alone{L.Failed{}}: {==}
    case L.Alone{L.Unfinished{}}: {==}
    case L.Together{+rows}:
      +untried = Nat.is_lt(0n, L.left(L.outcomes(rows)))
      Equal.trans(Bool, L.blocked(L.outcomes(rows)), Bool.or(untried, False{}), stopped(L.outcomes(rows)),
        Equal.cong(Bool, Bool, x => Bool.or(untried, x),
          Bool.and(Bool.not(L.silent(L.outcomes(rows))),
            Nat.is_eq(L.went(L.outcomes(rows)), L.count(L.outcomes(rows)))),
          False{}, a_reason_beside_plain_rows_means_one_stayed(rows)),
        Equal.trans(Bool, Bool.or(untried, False{}), untried, stopped(L.outcomes(rows)),
          or_nothing(untried), untried_rows_mean_a_stop(rows)))

law the_first_row_stays_first:
  for +over: Bool
  for +row: L.Outcome
  for +tried: List<&2, L.Outcome>
  for +later: List<&2, L.Outcome>
  {L.after(over, row <> tried, later) == row <> L.after(over, tried, later) : List<&2, L.Outcome>}

def the_first_row_stays_first(over, row, tried, later):
  match over:
    case True{}: {==}
    case False{}: {==}

law behind_a_row:
  for +row: L.Outcome
  for +rest: List<&2, L.Outcome>
  for +more: List<&2, L.Outcome>
  for same: {L.after(stopped(rest), L.acted(rest), L.acted(more)) ==
    L.acted(List.append(&2, L.Outcome, rest, more)) : List<&2, L.Outcome>}
  {L.after(stopped(rest), row <> L.acted(rest), L.acted(more)) ==
    row <> L.acted(List.append(&2, L.Outcome, rest, more)) : List<&2, L.Outcome>}

def behind_a_row(row, rest, more, same):
  +before = L.after(stopped(rest), L.acted(rest), L.acted(more))
  +whole = L.acted(List.append(&2, L.Outcome, rest, more))
  Equal.trans(List<&2, L.Outcome>,
    L.after(stopped(rest), row <> L.acted(rest), L.acted(more)), row <> before, row <> whole,
    the_first_row_stays_first(stopped(rest), row, L.acted(rest), L.acted(more)),
    Equal.cong(List<&2, L.Outcome>, List<&2, L.Outcome>, tail => row <> tail, before, whole, same))

law two_batches_are_one:
  for +rows: List<&2, L.Outcome>
  for +more: List<&2, L.Outcome>
  {L.after(stopped(rows), L.acted(rows), L.acted(more)) ==
    L.acted(List.append(&2, L.Outcome, rows, more)) : List<&2, L.Outcome>}

def two_batches_are_one(rows, more):
  match rows:
    case Nil{}: {==}
    case L.Went{} <> +rest: behind_a_row(L.Went{}, rest, more, two_batches_are_one(rest, more))
    case L.Kept{} <> +rest: behind_a_row(L.Kept{}, rest, more, two_batches_are_one(rest, more))
    case L.Failed{} <> _: {==}
    case L.Unfinished{} <> _: {==}

def L.any_batches_try_the_rows_one_batch_would(batches):
  match batches:
    case Nil{}: {==}
    case +batch <> +rest:
      +rows = L.asked(batch)
      Equal.trans(List<&2, L.Outcome>,
        L.after(L.blocked(rows), L.acted(rows), L.run(rest)),
        L.after(stopped(rows), L.acted(rows), L.run(rest)),
        L.acted(List.append(&2, L.Outcome, rows, L.chosen(rest))),
        Equal.cong(Bool, List<&2, L.Outcome>, over => L.after(over, L.acted(rows), L.run(rest)),
          L.blocked(rows), stopped(rows), the_page_stops_where_the_directory_did(batch)),
        Equal.trans(List<&2, L.Outcome>,
          L.after(stopped(rows), L.acted(rows), L.run(rest)),
          L.after(stopped(rows), L.acted(rows), L.acted(L.chosen(rest))),
          L.acted(List.append(&2, L.Outcome, rows, L.chosen(rest))),
          Equal.cong(List<&2, L.Outcome>, List<&2, L.Outcome>,
            later => L.after(stopped(rows), L.acted(rows), later),
            L.run(rest), L.acted(L.chosen(rest)), L.any_batches_try_the_rows_one_batch_would(rest)),
          two_batches_are_one(rows, L.chosen(rest))))

def either(flag: Bool, one: List<&2, L.Outcome>, other: List<&2, L.Outcome>) -> List<&2, L.Outcome>:
  match flag:
    case True{}: one
    case False{}: other

law the_rest_is_never_reached:
  for +row: L.Outcome
  for +rest: List<&2, L.Outcome>
  for stop: {L.stops(row) == True{} : Bool}
  {L.acted(row <> rest) == L.acted(row <> Nil{}) : List<&2, L.Outcome>}

def the_rest_is_never_reached(row, rest, stop):
  match row:
    case L.Went{}:
      Equal.cong(Bool, List<&2, L.Outcome>, x => either(x, L.Went{} <> Nil{}, L.Went{} <> L.acted(rest)),
        False{}, True{}, stop)
    case L.Kept{}:
      Equal.cong(Bool, List<&2, L.Outcome>, x => either(x, L.Kept{} <> Nil{}, L.Kept{} <> L.acted(rest)),
        False{}, True{}, stop)
    case L.Failed{}: {==}
    case L.Unfinished{}: {==}

def L.nothing_is_tried_after_a_stop(before, row, rest, stop):
  match before:
    case Nil{}: the_rest_is_never_reached(row, rest, stop)
    case L.Went{} <> +more:
      Equal.cong(List<&2, L.Outcome>, List<&2, L.Outcome>, tail => L.Went{} <> tail,
        L.acted(List.append(&2, L.Outcome, more, row <> rest)),
        L.acted(List.append(&2, L.Outcome, more, row <> Nil{})),
        L.nothing_is_tried_after_a_stop(more, row, rest, stop))
    case L.Kept{} <> +more:
      Equal.cong(List<&2, L.Outcome>, List<&2, L.Outcome>, tail => L.Kept{} <> tail,
        L.acted(List.append(&2, L.Outcome, more, row <> rest)),
        L.acted(List.append(&2, L.Outcome, more, row <> Nil{})),
        L.nothing_is_tried_after_a_stop(more, row, rest, stop))
    case L.Failed{} <> _: {==}
    case L.Unfinished{} <> _: {==}

def L.a_room_sent_with_others_could_hide_its_unfinished_cleanup(): {==}
