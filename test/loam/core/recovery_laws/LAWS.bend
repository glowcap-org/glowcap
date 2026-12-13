import Base

# Only the fields used by Batch.resolve to recognize a committed batch.
type Stamp is Data:
  Stamp{store: Nat, incarnation: Nat, revision: Nat, sequence: Nat}

def committed(ticket: Stamp) -> Stamp:
  match ticket:
    case Stamp{store, incarnation, revision, sequence}:
      Stamp{store, incarnation, 1n+revision, sequence}

def prior(mark: Stamp) -> Stamp:
  match mark:
    case Stamp{store, incarnation, revision, sequence}:
      Stamp{store, incarnation, Nat.sub(revision, 1n), sequence}

law committed_stamp_identifies_ticket:
  for +a: Stamp
  for +b: Stamp
  for +mark: Stamp
  for +left: {committed(a) == mark : Stamp}
  for +right: {committed(b) == mark : Stamp}
  {a == b : Stamp}

type Recovery is Data:
  StaleWriter{}
  Unchanged{}
  Committed{}
  RecoveryRequired{}

def writer_matches(ticket: Stamp, current: Stamp) -> Bool:
  match ticket current:
    case Stamp{store, incarnation, _, _} Stamp{owner, opening, _, _}:
      Bool.and(Nat.is_eq(owner, store), Nat.is_eq(opening, incarnation))

def unchanged(ticket: Stamp, current: Stamp) -> Bool:
  match ticket current:
    case Stamp{_, _, +revision, sequence} Stamp{_, _, seen_revision, seen_sequence}:
      Bool.and(Nat.is_eq(seen_revision, revision), Nat.is_lt(seen_sequence, sequence))

def confirms(ticket: Stamp, current: Stamp, ceiling: Nat) -> Bool:
  match ticket current:
    case Stamp{_, _, +revision, sequence} Stamp{_, _, seen_revision, seen_sequence}:
      Bool.and(Nat.is_lt(revision, ceiling),
        Bool.and(Nat.is_eq(seen_revision, 1n+revision), Nat.is_eq(seen_sequence, sequence)))

def decide(same_writer: Bool, absent: Bool, committed: Bool) -> Recovery:
  match same_writer absent committed:
    case False{} _ _: StaleWriter{}
    case True{} True{} _: Unchanged{}
    case True{} False{} True{}: Committed{}
    case True{} False{} False{}: RecoveryRequired{}

# The Zig revision ceiling is maxInt(u64). The model uses a symbolic ceiling.
def resolve(+ticket: Stamp, +current: Stamp, ceiling: Nat) -> Recovery:
  decide(writer_matches(ticket, current), unchanged(ticket, current), confirms(ticket, current, ceiling))

law foreign_writer_is_stale:
  for +ticket: Stamp
  for +current: Stamp
  for +ceiling: Nat
  for foreign: {writer_matches(ticket, current) == False{} : Bool}
  {resolve(ticket, current, ceiling) == StaleWriter{} : Recovery}

law absence_does_not_require_revision_headroom:
  for +store: Nat
  for +incarnation: Nat
  for +revision: Nat
  for +seen_sequence: Nat
  for +gap: Nat
  for +ceiling: Nat
  {resolve(Stamp{store, incarnation, revision, Nat.add(seen_sequence, 1n+gap)},
           Stamp{store, incarnation, revision, seen_sequence}, ceiling) == Unchanged{} : Recovery}

law exact_successor_receipt_commits:
  for +store: Nat
  for +incarnation: Nat
  for +revision: Nat
  for +sequence: Nat
  for +room: Nat
  {resolve(Stamp{store, incarnation, revision, sequence},
           Stamp{store, incarnation, 1n+revision, sequence},
           Nat.add(revision, 1n+room)) == Committed{} : Recovery}

law no_match_requires_recovery:
  for +ticket: Stamp
  for +current: Stamp
  for +ceiling: Nat
  for same: {writer_matches(ticket, current) == True{} : Bool}
  for no_absence: {unchanged(ticket, current) == False{} : Bool}
  for no_commit: {confirms(ticket, current, ceiling) == False{} : Bool}
  {resolve(ticket, current, ceiling) == RecoveryRequired{} : Recovery}

law exhausted_revision_cannot_confirm:
  for +store: Nat
  for +incarnation: Nat
  for +ceiling: Nat
  for +sequence: Nat
  for +current: Stamp
  {confirms(Stamp{store, incarnation, ceiling, sequence}, current, ceiling) == False{} : Bool}
