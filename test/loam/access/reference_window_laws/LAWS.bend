import Base

# A content's reference fields form a list, oldest first. A windowed append
# adds one reference at the end and drops from the front what the window no
# longer keeps, in the same commit. `keep` is the window's length.

# How many fields a list of `count` fields has past a window of `keep`.
def excess(+count: Nat, +keep: Nat) -> Nat:
  match count keep:
    case 0n _: 0n
    case 1n+more 0n: 1n+more
    case 1n+more 1n+room: excess(more, room)

# The fields an append drops: the excess of the list with the new field on it.
def dropped(held: Nat, keep: Nat) -> Nat:
  excess(1n+held, keep)

type Append is Data:
  Kept{dropped: Nat}
  Refused{}

# A window of no fields would drop the field it was asked to add.
def append(held: Nat, +keep: Nat) -> Append:
  match keep:
    case 0n: Refused{}
    case 1n+room: Kept{dropped(held, 1n+room)}

law a_window_of_nothing_is_refused:
  for +held: Nat
  {append(held, 0n) == Refused{} : Append}

# With room in the window the append drops nothing.
law an_append_with_room_drops_nothing:
  for +held: Nat
  for +spare: Nat
  {append(held, 1n+Nat.add(held, spare)) == Kept{0n} : Append}

# From a full window on, the append drops exactly what is past the window,
# so `keep` fields are left however many were held.
law an_append_past_the_window_drops_the_excess:
  for +room: Nat
  for +over: Nat
  {append(Nat.add(room, over), 1n+room) == Kept{over} : Append}

def length(+fields: List<&2, Nat>) -> Nat:
  match fields:
    case Nil{}: 0n
    case field <> rest: 1n+length(rest)

def join(+older: List<&2, Nat>, newer: List<&2, Nat>) -> List<&2, Nat>:
  match older:
    case Nil{}: newer
    case field <> rest: field <> join(rest, newer)

def drop_oldest(+count: Nat, +fields: List<&2, Nat>) -> List<&2, Nat>:
  match count fields:
    case 0n _: fields
    case 1n+more Nil{}: Nil{}
    case 1n+more field <> rest: drop_oldest(more, rest)

# Dropping from the front leaves the newest fields, in their order, for every
# way the list splits into the dropped and the kept.
law the_survivors_are_the_newest:
  for +older: List<&2, Nat>
  for +newer: List<&2, Nat>
  {drop_oldest(length(older), join(older, newer)) == newer : List<&2, Nat>}
