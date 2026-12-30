import Base
import ./LAWS.bend as L

law recover_prior:
  for +ticket: L.Stamp
  {L.prior(L.committed(ticket)) == ticket : L.Stamp}

def recover_prior(ticket):
  match ticket:
    case L.Stamp{store, incarnation, 0n, sequence}: {==}
    case L.Stamp{store, incarnation, 1n+revision, sequence}: {==}

def L.committed_stamp_identifies_ticket(a, b, mark, left, right):
  %recover_prior(a) : {_ == b : L.Stamp}
  %recover_prior(b) : {L.prior(L.committed(a)) == _ : L.Stamp}
  %Equal.sym(L.Stamp, L.committed(a), mark, left) : {
    L.prior(_) == L.prior(L.committed(b)) : L.Stamp}
  %Equal.sym(L.Stamp, L.committed(b), mark, right) : {
    L.prior(mark) == L.prior(_) : L.Stamp}
  {==}

law same_number:
  for +value: Nat
  {Nat.is_eq(value, value) == True{} : Bool}

def same_number(value):
  match value:
    case 0n: {==}
    case 1n+rest: same_number(rest)

law successor_is_distinct:
  for +value: Nat
  {Nat.is_eq(1n+value, value) == False{} : Bool}

def successor_is_distinct(value):
  match value:
    case 0n: {==}
    case 1n+rest: successor_is_distinct(rest)

law lower_than_later:
  for +value: Nat
  for +gap: Nat
  {Nat.is_lt(value, Nat.add(value, 1n+gap)) == True{} : Bool}

def lower_than_later(value, gap):
  match value:
    case 0n: {==}
    case 1n+rest: lower_than_later(rest, gap)

law not_lower_than_self:
  for +value: Nat
  {Nat.is_lt(value, value) == False{} : Bool}

def not_lower_than_self(value):
  match value:
    case 0n: {==}
    case 1n+rest: not_lower_than_self(rest)

law both_true:
  for +left: Bool
  for +right: Bool
  for l: {left == True{} : Bool}
  for r: {right == True{} : Bool}
  {Bool.and(left, right) == True{} : Bool}

def both_true(left, right, l, r):
  %l : {Bool.and(left, right) == Bool.and(_, True{}) : Bool}
  %r : {Bool.and(left, right) == Bool.and(left, _) : Bool}
  {==}

law writer_agrees:
  for +store: Nat
  for +incarnation: Nat
  for +revision: Nat
  for +sequence: Nat
  for +seen_revision: Nat
  for +seen_sequence: Nat
  {L.writer_matches(L.Stamp{store, incarnation, revision, sequence},
    L.Stamp{store, incarnation, seen_revision, seen_sequence}) == True{} : Bool}

def writer_agrees(store, incarnation, revision, sequence, seen_revision, seen_sequence):
  both_true(Nat.is_eq(store, store), Nat.is_eq(incarnation, incarnation),
    same_number(store), same_number(incarnation))

def L.foreign_writer_is_stale(ticket, current, ceiling, foreign):
  %foreign : {L.resolve(ticket, current, ceiling) ==
    L.decide(_, L.unchanged(ticket, current), L.confirms(ticket, current, ceiling)) : L.Recovery}
  {==}

def L.absence_does_not_require_revision_headroom(store, incarnation, revision, seen_sequence, gap, ceiling):
  +later: Nat = Nat.add(seen_sequence, 1n+gap)
  +ticket: L.Stamp = L.Stamp{store, incarnation, revision, later}
  +current: L.Stamp = L.Stamp{store, incarnation, revision, seen_sequence}
  is_absent = both_true(Nat.is_eq(revision, revision), Nat.is_lt(seen_sequence, later),
    same_number(revision), lower_than_later(seen_sequence, gap))
  %writer_agrees(store, incarnation, revision, later, revision, seen_sequence) : {
    L.resolve(ticket, current, ceiling) == L.decide(_, True{}, L.confirms(ticket, current, ceiling)) : L.Recovery}
  %is_absent : {L.resolve(ticket, current, ceiling) ==
    L.decide(L.writer_matches(ticket, current), _, L.confirms(ticket, current, ceiling)) : L.Recovery}
  {==}

law successor_refuses_absence:
  for +store: Nat
  for +incarnation: Nat
  for +revision: Nat
  for +sequence: Nat
  {L.unchanged(L.Stamp{store, incarnation, revision, sequence},
    L.Stamp{store, incarnation, 1n+revision, sequence}) == False{} : Bool}

def successor_refuses_absence(store, incarnation, revision, sequence):
  %successor_is_distinct(revision) : {
    Bool.and(Nat.is_eq(1n+revision, revision), Nat.is_lt(sequence, sequence)) ==
    Bool.and(_, Nat.is_lt(sequence, sequence)) : Bool}
  {==}

def L.exact_successor_receipt_commits(store, incarnation, revision, sequence, room):
  +ticket: L.Stamp = L.Stamp{store, incarnation, revision, sequence}
  +current: L.Stamp = L.Stamp{store, incarnation, 1n+revision, sequence}
  +ceiling: Nat = Nat.add(revision, 1n+room)
  stamps_match = both_true(Nat.is_eq(1n+revision, 1n+revision), Nat.is_eq(sequence, sequence),
    same_number(1n+revision), same_number(sequence))
  is_commit = both_true(Nat.is_lt(revision, ceiling),
    Bool.and(Nat.is_eq(1n+revision, 1n+revision), Nat.is_eq(sequence, sequence)),
    lower_than_later(revision, room), stamps_match)
  %writer_agrees(store, incarnation, revision, sequence, 1n+revision, sequence) : {
    L.resolve(ticket, current, ceiling) == L.decide(_, False{}, True{}) : L.Recovery}
  %successor_refuses_absence(store, incarnation, revision, sequence) : {
    L.resolve(ticket, current, ceiling) == L.decide(L.writer_matches(ticket, current), _, True{}) : L.Recovery}
  %is_commit : {L.resolve(ticket, current, ceiling) ==
    L.decide(L.writer_matches(ticket, current), L.unchanged(ticket, current), _) : L.Recovery}
  {==}

def L.no_match_requires_recovery(ticket, current, ceiling, same, no_absence, no_commit):
  %same : {L.resolve(ticket, current, ceiling) == L.decide(_, False{}, False{}) : L.Recovery}
  %no_absence : {L.resolve(ticket, current, ceiling) ==
    L.decide(L.writer_matches(ticket, current), _, False{}) : L.Recovery}
  %no_commit : {L.resolve(ticket, current, ceiling) ==
    L.decide(L.writer_matches(ticket, current), L.unchanged(ticket, current), _) : L.Recovery}
  {==}

def L.exhausted_revision_cannot_confirm(store, incarnation, ceiling, sequence, current):
  match current:
    case L.Stamp{owner, opening, seen_revision, seen_sequence}:
      %not_lower_than_self(ceiling) : {
        L.confirms(L.Stamp{store, incarnation, ceiling, sequence}, current, ceiling) ==
        Bool.and(_, Bool.and(Nat.is_eq(seen_revision, 1n+ceiling), Nat.is_eq(seen_sequence, sequence))) : Bool}
      {==}

def L.another_ticket_cannot_settle(result, before, after):
  {==}

def L.unresolved_read_keeps_both_balances(before, after):
  {==}

def L.stale_writer_keeps_both_balances(before, after):
  {==}

def L.a_failed_final_step_keeps_the_loan(ticket, current, ceiling, before, used, absent):
  %Equal.sym(L.Recovery, L.resolve(ticket, current, ceiling), L.Unchanged{}, absent) : {
    L.settle(True{}, _, before, L.Balance{used, 0n}) == L.Settled{before} : L.Account}
  {==}

def L.only_the_confirmed_measure_becomes_visible(ticket, current, ceiling, before, after, confirmed):
  %Equal.sym(L.Recovery, L.resolve(ticket, current, ceiling), L.Committed{}, confirmed) : {
    L.settle(True{}, _, before, after) == L.Settled{after} : L.Account}
  {==}
