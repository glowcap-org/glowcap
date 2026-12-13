import Base

# Key parsing is owned by Zig. This planner takes the result of parsing and
# abstracts hints and explicit posture as values it must preserve or ignore.
type Shape is Data:
  Signaling{}
  Rendezvous{}

type Posture is Data:
  Redeem{}
  Explicit{code: Nat}
  Missing{}

type Plan is Data:
  BadKey{}
  Channel{shape: Shape}

type Publication is Data:
  Locator{designator: Nat, hints: List<&2, Nat>}

def channel(+shape: Shape, +valid_key: Bool, +_hints: List<&2, Nat>, +_posture: Posture) -> Plan:
  match valid_key:
    case False{}: BadKey{}
    case True{}: Channel{shape}

def key_locator(+key: Nat, +hints: List<&2, Nat>) -> Publication:
  Locator{key, hints}

law channel_preserves_the_profile_shape_for_a_valid_key:
  for +shape: Shape
  for +hints: List<&2, Nat>
  for +posture: Posture
  {channel(shape, True{}, hints, posture) == Channel{shape} : Plan}

law channel_refuses_an_invalid_key_for_every_hint_and_posture:
  for +shape: Shape
  for +hints: List<&2, Nat>
  for +posture: Posture
  {channel(shape, False{}, hints, posture) == BadKey{} : Plan}

law a_key_locator_signs_the_key_and_publishes_every_address_in_order:
  for +key: Nat
  for +hints: List<&2, Nat>
  {key_locator(key, hints) == Locator{key, hints} : Publication}
