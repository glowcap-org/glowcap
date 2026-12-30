import Base

# Sums, differences, and order of sizes, for the proofs of these books.

law sum_associates:
  for +a: Nat
  for +b: Nat
  for +c: Nat
  {Nat.add(Nat.add(a, b), c) == Nat.add(a, Nat.add(b, c)) : Nat}

def sum_associates(a, b, c):
  match a:
    case 0n: {==}
    case 1n+n:
      %sum_associates(n, b, c) : {1n+Nat.add(Nat.add(n, b), c) == 1n+_ : Nat}
      {==}

law nothing_more:
  for +a: Nat
  {Nat.add(a, 0n) == a : Nat}

def nothing_more(a):
  match a:
    case 0n: {==}
    case 1n+n:
      %nothing_more(n) : {1n+Nat.add(n, 0n) == 1n+_ : Nat}
      {==}

law add_after:
  for +a: Nat
  for +b: Nat
  {Nat.add(a, 1n+b) == 1n+Nat.add(a, b) : Nat}

def add_after(a, b):
  match a:
    case 0n: {==}
    case 1n+n:
      %add_after(n, b) : {1n+Nat.add(n, 1n+b) == 1n+_ : Nat}
      {==}

law sum_commutes:
  for +a: Nat
  for +b: Nat
  {Nat.add(a, b) == Nat.add(b, a) : Nat}

def sum_commutes(a, b):
  match a:
    case 0n: Equal.sym(Nat, Nat.add(b, 0n), b, nothing_more(b))
    case 1n+n:
      %Equal.sym(Nat, Nat.add(b, 1n+n), 1n+Nat.add(b, n), add_after(b, n)) : {1n+Nat.add(n, b) == _ : Nat}
      %sum_commutes(n, b) : {1n+Nat.add(n, b) == 1n+_ : Nat}
      {==}

# The first of three moves behind the second.
law sum_swaps:
  for +a: Nat
  for +b: Nat
  for +c: Nat
  {Nat.add(a, Nat.add(b, c)) == Nat.add(b, Nat.add(a, c)) : Nat}

def sum_swaps(a, b, c):
  %sum_associates(b, a, c) : {Nat.add(a, Nat.add(b, c)) == _ : Nat}
  %sum_associates(a, b, c) : {_ == Nat.add(Nat.add(b, a), c) : Nat}
  %sum_commutes(a, b) : {Nat.add(Nat.add(a, b), c) == Nat.add(_, c) : Nat}
  {==}

law taking_back_what_was_added:
  for +a: Nat
  for +b: Nat
  {Nat.sub(Nat.add(a, b), a) == b : Nat}

def taking_back_what_was_added(a, b):
  match a b:
    case 0n 0n: {==}
    case 0n 1n+_: {==}
    case 1n+n +b: taking_back_what_was_added(n, b)

def choose(which: Bool, no: Bool, yes: Bool) -> Bool:
  match which:
    case False{}: no
    case True{}: yes

# No answer is both.
law not_both:
  for +a: Bool
  for +b: Bool
  for clash: {False{} == True{} : Bool}
  {a == b : Bool}

def not_both(a, b, clash):
  Equal.cong(Bool, Bool, x => choose(x, a, b), False{}, True{}, clash)

law least:
  for +a: Nat
  {Nat.is_le(0n, a) == True{} : Bool}

def least(a):
  match a:
    case 0n: {==}
    case 1n+_: {==}

law same:
  for +a: Nat
  {Nat.is_le(a, a) == True{} : Bool}

def same(a):
  match a:
    case 0n: {==}
    case 1n+n: same(n)

law onward:
  for +a: Nat
  for +b: Nat
  for +c: Nat
  for +one: {Nat.is_le(a, b) == True{} : Bool}
  for +two: {Nat.is_le(b, c) == True{} : Bool}
  {Nat.is_le(a, c) == True{} : Bool}

def onward(a, b, c, one, two):
  match a b c:
    case 0n _ +c: least(c)
    case 1n+x 0n +c: not_both(Nat.is_le(1n+x, c), True{}, one)
    case 1n+x 1n+y 0n: two
    case 1n+x 1n+y 1n+z: onward(x, y, z, one, two)

law more_is_more:
  for +a: Nat
  for +b: Nat
  {Nat.is_le(a, Nat.add(a, b)) == True{} : Bool}

def more_is_more(a, b):
  match a:
    case 0n: least(b)
    case 1n+n: more_is_more(n, b)

law less_is_less:
  for +a: Nat
  for +b: Nat
  {Nat.is_le(Nat.sub(a, b), a) == True{} : Bool}

law one_more:
  for +a: Nat
  {Nat.is_le(a, 1n+a) == True{} : Bool}

def one_more(a):
  match a:
    case 0n: {==}
    case 1n+n: one_more(n)

def less_is_less(a, b):
  match a b:
    case 0n _: {==}
    case 1n+n 0n: same(n)
    case 1n+n 1n+m: onward(Nat.sub(n, m), n, 1n+n, less_is_less(n, m), one_more(n))

# What fits in the room under a top leaves the sum under any limit that is
# over both the top and what was there.
law fits_under:
  for +had: Nat
  for +more: Nat
  for +top: Nat
  for +limit: Nat
  for +fits: {Nat.is_le(more, Nat.sub(top, had)) == True{} : Bool}
  for +above: {Nat.is_le(top, limit) == True{} : Bool}
  for +over: {Nat.is_le(had, limit) == True{} : Bool}
  {Nat.is_le(Nat.add(had, more), limit) == True{} : Bool}

law nothing_fits_in_no_room:
  for +had: Nat
  for +more: Nat
  for +limit: Nat
  for +fits: {Nat.is_le(more, 0n) == True{} : Bool}
  for +over: {Nat.is_le(had, limit) == True{} : Bool}
  {Nat.is_le(Nat.add(had, more), limit) == True{} : Bool}

def nothing_fits_in_no_room(had, more, limit, fits, over):
  match more:
    case 0n:
      %Equal.sym(Nat, Nat.add(had, 0n), had, nothing_more(had)) : {Nat.is_le(_, limit) == True{} : Bool}
      over
    case 1n+n: not_both(Nat.is_le(Nat.add(had, 1n+n), limit), True{}, fits)

def fits_under(had, more, top, limit, fits, above, over):
  match had top limit:
    case 0n 0n +l: nothing_fits_in_no_room(0n, more, l, fits, over)
    case 0n 1n+t +l: onward(more, 1n+t, l, fits, above)
    case 1n+h 0n +l: nothing_fits_in_no_room(1n+h, more, l, fits, over)
    case 1n+h 1n+t 0n: over
    case 1n+h 1n+t 1n+l: fits_under(h, more, t, l, fits, above, over)

law first_is_no_more_than_the_larger:
  for +a: Nat
  for +b: Nat
  {Nat.is_le(a, Nat.max(a, b)) == True{} : Bool}

def first_is_no_more_than_the_larger(a, b):
  match a b:
    case 0n +b: least(b)
    case 1n+n 0n: same(n)
    case 1n+n 1n+m: first_is_no_more_than_the_larger(n, m)

law second_is_no_more_than_the_larger:
  for +a: Nat
  for +b: Nat
  {Nat.is_le(b, Nat.max(a, b)) == True{} : Bool}

def second_is_no_more_than_the_larger(a, b):
  match a b:
    case 0n +b: same(b)
    case 1n+n 0n: {==}
    case 1n+n 1n+m: second_is_no_more_than_the_larger(n, m)

law first_of_both:
  for +a: Bool
  for +b: Bool
  for both: {Bool.and(a, b) == True{} : Bool}
  {a == True{} : Bool}

def first_of_both(a, b, both):
  match a:
    case True{}: {==}
    case False{}: both

law second_of_both:
  for +a: Bool
  for +b: Bool
  for both: {Bool.and(a, b) == True{} : Bool}
  {b == True{} : Bool}

def second_of_both(a, b, both):
  match a:
    case True{}: both
    case False{}: not_both(b, True{}, both)

# Giving back part of what is there adds it to the room.
law room_comes_back:
  for +rest: Nat
  for +part: Nat
  for +top: Nat
  for +under: {Nat.is_le(Nat.add(rest, part), top) == True{} : Bool}
  {Nat.add(Nat.sub(top, Nat.add(rest, part)), part) == Nat.sub(top, rest) : Nat}

law room_and_part:
  for +part: Nat
  for +top: Nat
  for +under: {Nat.is_le(part, top) == True{} : Bool}
  {Nat.add(Nat.sub(top, part), part) == top : Nat}

def room_and_part(part, top, under):
  match part top:
    case 0n 0n: {==}
    case 0n 1n+t: nothing_more(1n+t)
    case 1n+p 0n: Equal.cong(Bool, Nat, x => Bool.pick(Nat, x, 0n, 1n+p), False{}, True{}, under)
    case 1n+p 1n+t:
      %Equal.sym(Nat, Nat.add(Nat.sub(t, p), 1n+p), 1n+Nat.add(Nat.sub(t, p), p), add_after(Nat.sub(t, p), p)) : {
        _ == 1n+t : Nat}
      %room_and_part(p, t, under) : {1n+Nat.add(Nat.sub(t, p), p) == 1n+_ : Nat}
      {==}

law nothing_taken:
  for +a: Nat
  {Nat.sub(a, 0n) == a : Nat}

def nothing_taken(a):
  match a:
    case 0n: {==}
    case 1n+_: {==}

def room_comes_back(rest, part, top, under):
  match rest top:
    case 0n +t:
      Equal.trans(Nat, Nat.add(Nat.sub(t, part), part), t, Nat.sub(t, 0n), room_and_part(part, t, under),
        Equal.sym(Nat, Nat.sub(t, 0n), t, nothing_taken(t)))
    case 1n+r 0n: Equal.cong(Bool, Nat, x => Bool.pick(Nat, x, 0n, part), False{}, True{}, under)
    case 1n+r 1n+t: room_comes_back(r, part, t, under)

law more_before:
  for +a: Nat
  for +b: Nat
  {Nat.is_le(b, Nat.add(a, b)) == True{} : Bool}

def more_before(a, b):
  %sum_commutes(b, a) : {Nat.is_le(b, _) == True{} : Bool}
  more_is_more(b, a)

law both_grow:
  for +a: Nat
  for +b: Nat
  for +c: Nat
  for +d: Nat
  for +one: {Nat.is_le(a, c) == True{} : Bool}
  for +two: {Nat.is_le(b, d) == True{} : Bool}
  {Nat.is_le(Nat.add(a, b), Nat.add(c, d)) == True{} : Bool}

def both_grow(a, b, c, d, one, two):
  match a c:
    case 0n +c: onward(b, d, Nat.add(c, d), two, more_before(c, d))
    case 1n+x 0n: not_both(Nat.is_le(Nat.add(1n+x, b), d), True{}, one)
    case 1n+x 1n+y: both_grow(x, b, y, d, one, two)

law the_larger_is_no_more_than_a_limit:
  for +a: Nat
  for +b: Nat
  for +limit: Nat
  for +one: {Nat.is_le(a, limit) == True{} : Bool}
  for +two: {Nat.is_le(b, limit) == True{} : Bool}
  {Nat.is_le(Nat.max(a, b), limit) == True{} : Bool}

def the_larger_is_no_more_than_a_limit(a, b, limit, one, two):
  match a b limit:
    case 0n _ _: two
    case 1n+_ 0n _: one
    case 1n+_ 1n+_ 0n: one
    case 1n+x 1n+y 1n+z: the_larger_is_no_more_than_a_limit(x, y, z, one, two)

law widths_grow:
  for +a: Nat
  for +b: Nat
  for +width: Nat
  for +one: {Nat.is_le(a, b) == True{} : Bool}
  {Nat.is_le(Nat.mul(a, width), Nat.mul(b, width)) == True{} : Bool}

def widths_grow(a, b, width, one):
  match a b:
    case 0n +b: least(Nat.mul(b, width))
    case 1n+x 0n: not_both(Nat.is_le(Nat.mul(1n+x, width), 0n), True{}, one)
    case 1n+x 1n+y: both_grow(width, Nat.mul(x, width), width, Nat.mul(y, width), same(width), widths_grow(x, y, width, one))

# What a sum takes past its first part is what fits after that part.
law the_rest_fits:
  for +first: Nat
  for +rest: Nat
  for +room: Nat
  for +fits: {Nat.is_le(Nat.add(first, rest), room) == True{} : Bool}
  {Nat.is_le(rest, Nat.sub(room, first)) == True{} : Bool}

def the_rest_fits(first, rest, room, fits):
  match first room:
    case 0n +r:
      %Equal.sym(Nat, Nat.sub(r, 0n), r, nothing_taken(r)) : {Nat.is_le(rest, _) == True{} : Bool}
      fits
    case 1n+f 0n: not_both(Nat.is_le(rest, 0n), True{}, fits)
    case 1n+f 1n+r: the_rest_fits(f, rest, r, fits)
