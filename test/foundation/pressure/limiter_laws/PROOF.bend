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

def L.both_measures_must_fit(kept, loan, a, b):
  %Equal.sym(Bool, L.reaches(kept, Nat.add(kept, a)), True{}, within(kept, a)) :
    {Bool.and(_, L.reaches(loan, Nat.add(loan, b))) == True{} : Bool}
  within(loan, b)

def L.unused_collection_room_cannot_cover_kept_bytes(removal, excess, loan, reserve):
  %Equal.sym(Bool, L.reaches(1n+Nat.add(removal, excess), removal), False{}, short(removal, excess)) :
    {Bool.and(_, L.reaches(loan, reserve)) == False{} : Bool}
  {==}

def L.unused_kept_room_cannot_hide_a_loan(kept, extra, reserve, excess):
  %Equal.sym(Bool, L.reaches(kept, Nat.add(kept, extra)), True{}, within(kept, extra)) :
    {Bool.and(_, L.reaches(1n+Nat.add(reserve, excess), reserve)) == False{} : Bool}
  short(reserve, excess)

def L.both_ceilings_allow_the_request(kept, more, a, b):
  L.both_measures_must_fit(Nat.add(kept, 1n+more), Nat.add(kept, 1n+more), a, b)

law one_short:
  for +kept: Nat
  for +more: Nat
  {L.fits(Nat.add(kept, more), kept, 1n+more) == False{} : Bool}

def one_short(kept, more):
  match kept:
    case 0n: above(more)
    case 1n+k: one_short(k, more)

def L.a_higher_cap_never_overrides_the_purpose(kept, more, extra):
  %Equal.sym(Bool, L.fits(Nat.add(Nat.add(kept, 1n+more), extra), kept, 1n+more), True{}, within(Nat.add(kept, 1n+more), extra)) :
    {Bool.and(_, L.fits(Nat.add(kept, more), kept, 1n+more)) == False{} : Bool}
  one_short(kept, more)

def L.a_lower_cap_holds_even_when_the_purpose_has_room(kept, more, purpose):
  %Equal.sym(Bool, L.fits(Nat.add(kept, more), kept, 1n+more), False{}, one_short(kept, more)) :
    {Bool.and(_, L.fits(purpose, kept, 1n+more)) == False{} : Bool}
  {==}
