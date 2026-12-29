import Base

# A region that scrolls. `top` is where the reader is, `end` is the furthest
# they can go, and `ended` is whether they are kept at the end. `near` is how
# close a downward scroll must stop to be taken there. No law picks a value
# for it.
type Region is Data:
  Region{ended: Bool, top: Nat, end: Nat}

type Moved is Data:
  Upward{}
  Still{}
  Downward{}

type Change is Data:
  Grow{size: Nat}
  Shrink{size: Nat}

def nothing(left: Nat) -> Bool:
  match left:
    case 0n: True{}
    case 1n+_: False{}

def reads_end(was: Bool, moved: Moved, left: Nat, near: Nat) -> Bool:
  match moved:
    case Upward{}: nothing(left)
    case Still{}: was
    case Downward{}: Nat.is_le(left, near)

# The write made after layout and before paint.
def placed(ended: Bool, shown: Bool, top: Nat, +end: Nat) -> Region:
  match ended shown:
    case True{} _: Region{True{}, end, end}
    case False{} True{}: Region{True{}, end, end}
    case False{} False{}: Region{False{}, top, end}

def place(ended: Bool, +top: Nat, +end: Nat) -> Region:
  placed(ended, Nat.is_le(end, top), top, end)

# Content that shrinks past the reader takes them up with its end, and the
# browser reports that as an upward scroll.
def shrunk(fits: Bool, was: Bool, near: Nat, +top: Nat, +end: Nat) -> Region:
  match fits:
    case True{}: place(reads_end(was, Still{}, 0n, near), top, end)
    case False{}: place(reads_end(was, Upward{}, 0n, near), end, end)

def height(change: Change, end: Nat) -> Nat:
  match change:
    case Grow{size}: Nat.add(end, size)
    case Shrink{size}: Nat.sub(end, size)

def laid_out(change: Change, near: Nat, region: Region) -> Region:
  match change region:
    case Grow{size} Region{was, top, end}:
      place(reads_end(was, Still{}, 0n, near), top, Nat.add(end, size))
    case Shrink{size} Region{was, +top, end}:
      +less = Nat.sub(end, size)
      shrunk(Nat.is_le(top, less), was, near, top, less)

def content(changes: List<&2, Change>, +near: Nat, region: Region) -> Region:
  match changes:
    case Nil{}: region
    case change <> rest: content(rest, near, laid_out(change, near, region))

def heights(changes: List<&2, Change>, end: Nat) -> Nat:
  match changes:
    case Nil{}: end
    case change <> rest: heights(rest, height(change, end))

def grown(sizes: List<&2, Nat>, +near: Nat, region: Region) -> Region:
  match sizes:
    case Nil{}: region
    case size <> rest: grown(rest, near, laid_out(Grow{size}, near, region))

def total(sizes: List<&2, Nat>, end: Nat) -> Nat:
  match sizes:
    case Nil{}: end
    case size <> rest: total(rest, Nat.add(end, size))

# The reader's own scrolls. Nothing is written until content next changes.
def up(+far: Nat, near: Nat, region: Region) -> Region:
  match region:
    case Region{was, +top, +end}:
      +now = Nat.sub(top, far)
      Region{reads_end(was, Upward{}, Nat.sub(end, now), near), now, end}

def down(+far: Nat, near: Nat, region: Region) -> Region:
  match region:
    case Region{was, top, +end}:
      +now = Nat.add(top, far)
      Region{reads_end(was, Downward{}, Nat.sub(end, now), near), Nat.min(now, end), end}

law any_content_change_leaves_a_reader_at_the_end_on_the_new_end:
  for +near: Nat
  for +top: Nat
  for +end: Nat
  for +change: Change
  for +rest: List<&2, Change>
  {content(change <> rest, near, Region{True{}, top, end}) ==
    Region{True{}, heights(rest, height(change, end)), heights(rest, height(change, end))} : Region}

# One pixel is enough, however large `near` is.
law any_scroll_up_leaves_the_end:
  for +near: Nat
  for +was: Bool
  for +top: Nat
  for +end: Nat
  for +less: Nat
  for within: {Nat.is_le(1n+top, end) == True{} : Bool}
  {up(1n+less, near, Region{was, 1n+top, end}) == Region{False{}, Nat.sub(top, less), end} : Region}

law content_that_lands_below_a_reader_never_moves_them:
  for +sizes: List<&2, Nat>
  for +near: Nat
  for +top: Nat
  for +end: Nat
  for away: {Nat.is_le(end, top) == False{} : Bool}
  {grown(sizes, near, Region{False{}, top, end}) == Region{False{}, top, total(sizes, end)} : Region}

law content_that_shrinks_below_a_reader_never_moves_them:
  for +near: Nat
  for +top: Nat
  for +end: Nat
  for +size: Nat
  for fits: {Nat.is_le(top, Nat.sub(end, size)) == True{} : Bool}
  for away: {Nat.is_le(Nat.sub(end, size), top) == False{} : Bool}
  {laid_out(Shrink{size}, near, Region{False{}, top, end}) ==
    Region{False{}, top, Nat.sub(end, size)} : Region}

law a_scroll_down_that_stops_near_the_end_is_kept_there_again:
  for +near: Nat
  for +was: Bool
  for +top: Nat
  for +end: Nat
  for +far: Nat
  for +change: Change
  for +rest: List<&2, Change>
  for close: {Nat.is_le(Nat.sub(end, Nat.add(top, far)), near) == True{} : Bool}
  {content(change <> rest, near, down(far, near, Region{was, top, end})) ==
    Region{True{}, heights(rest, height(change, end)), heights(rest, height(change, end))} : Region}

law a_scroll_down_that_stops_farther_off_goes_on_reading:
  for +near: Nat
  for +was: Bool
  for +top: Nat
  for +end: Nat
  for +far: Nat
  for +off: {Nat.is_le(Nat.sub(end, Nat.add(top, far)), near) == False{} : Bool}
  {down(far, near, Region{was, top, end}) == Region{False{}, Nat.add(top, far), end} : Region}
