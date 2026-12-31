import Base
import ./LAWS.bend as L

law within:
  for +mark: Nat
  for +extra: Nat
  {L.reaches(mark, Nat.add(mark, extra)) == True{} : Bool}

def within(mark, extra):
  match mark:
    case 0n: {==}
    case 1n+rest: within(rest, extra)

law short:
  for +level: Nat
  for +extra: Nat
  {L.reaches(1n+Nat.add(level, extra), level) == False{} : Bool}

def short(level, extra):
  match level:
    case 0n: {==}
    case 1n+rest: short(rest, extra)

def L.new_work_is_refused_at_or_above_the_soft_limit(soft, excess):
  within(soft, excess)

def L.new_work_is_not_refused_below_the_soft_limit(kept, gap):
  short(kept, gap)

def L.a_request_within_its_ceiling_fits(counted, bytes, slack):
  within(Nat.add(counted, bytes), slack)

law past:
  for +room: Nat
  for +excess: Nat
  {L.reaches(Nat.add(room, 1n+excess), room) == False{} : Bool}

def past(room, excess):
  match room:
    case 0n: {==}
    case 1n+rest: past(rest, excess)

def L.a_request_past_its_ceiling_is_refused(counted, room, excess):
  match counted:
    case 0n: past(room, excess)
    case 1n+rest: L.a_request_past_its_ceiling_is_refused(rest, room, excess)

law same:
  for +level: Nat
  {L.reaches(level, level) == True{} : Bool}

def same(level):
  match level:
    case 0n: {==}
    case 1n+rest: same(rest)

law above:
  for +level: Nat
  {L.reaches(1n+level, level) == False{} : Bool}

def above(level):
  match level:
    case 0n: {==}
    case 1n+rest: above(rest)

def L.waiting_ends_at_the_level_named(level, bytes):
  same(Nat.add(level, bytes))

def L.one_byte_above_the_level_named_still_waits(level, bytes):
  above(Nat.add(level, 1n+bytes))

law shift_back:
  for +left: Nat
  for +right: Nat
  {1n+Nat.add(left, right) == Nat.add(left, 1n+right) : Nat}

def shift_back(left, right):
  match left:
    case 0n: {==}
    case 1n+rest:
      %shift_back(rest, right) : {1n+1n+Nat.add(rest, right) == 1n+_ : Nat}
      {==}

law under:
  for +bytes: Nat
  for +gap: Nat
  for +slack: Nat
  {L.reaches(bytes, 1n+Nat.add(gap, Nat.add(bytes, slack))) == True{} : Bool}

def under(bytes, gap, slack):
  match bytes:
    case 0n: {==}
    case 1n+rest:
      %shift_back(gap, Nat.add(rest, slack)) : {L.reaches(rest, _) == True{} : Bool}
      under(rest, gap, slack)

def L.new_work_within_the_band_fits_from_below_the_soft_limit(kept, gap, bytes, slack):
  match kept:
    case 0n: under(bytes, gap, slack)
    case 1n+rest: L.new_work_within_the_band_fits_from_below_the_soft_limit(rest, gap, bytes, slack)
