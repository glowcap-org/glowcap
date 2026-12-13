import Base
import ./LAWS.bend as L

def L.confirmed_write_precedes_later_output(remaining, queued): {==}

def L.outstanding_write_hides_later_output(remaining, queued): {==}

law exact_budget:
  for +remaining: Nat
  {L.stall(remaining, L.pending(remaining)) == L.Failed{} : L.Write}

def exact_budget(remaining):
  match remaining:
    case 0n: {==}
    case 1n+rest: exact_budget(rest)

def L.stall_for_remaining_budget_closes_writer(remaining):
  exact_budget(remaining)

def L.expired_receipt_cannot_be_revived(history):
  match history:
    case []: {==}
    case event <> rest: L.expired_receipt_cannot_be_revived(rest)

def L.expiry_releases_queued_output(remaining, queued):
  Equal.cong(L.Write, L.Head, write => L.head(write, 1n+queued),
    L.stall(remaining, L.pending(remaining)), L.Failed{}, exact_budget(remaining))

def L.blocked_untracked_front_releases_queued_answers(remaining, queued_receipts):
  Equal.cong(L.Write, L.Tail, write => L.retire_untracked(write, queued_receipts),
    L.stall(remaining, L.pending(remaining)), L.Failed{}, exact_budget(remaining))

def L.fencing_settles_only_missing_receipts_and_never_manufactures_success(receipt):
  match receipt:
    case L.Missing{}: {==}
    case L.Confirmed{}: {==}
    case L.Rejected{}: {==}
