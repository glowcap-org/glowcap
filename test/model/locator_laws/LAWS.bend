import Base

# Pinned Locators draft, "peer Locator" and "Sturdyref Locator".
# Naturals stand for equality-preserving names and opaque hint maps.
# URI/Syrup parsing, routing, and signed-record equality are separate.
type Locator is Data:
  Locator{transport: Nat, designator: Nat, hints: Nat}

type SturdyRef is Data:
  SturdyRef{peer: Locator, swiss: Nat}

def same_peer(+a: Locator, +b: Locator) -> Bool:
  match a b:
    case Locator{at, ad, _} Locator{bt, bd, _}:
      Bool.and(Nat.is_eq(at, bt), Nat.is_eq(ad, bd))

def same_sturdyref(+a: SturdyRef, +b: SturdyRef) -> Bool:
  match a b:
    case SturdyRef{ap, an} SturdyRef{bp, bn}:
      Bool.and(same_peer(ap, bp), Nat.is_eq(an, bn))

law peer_compares_transport_and_designator:
  for +at: Nat
  for +ad: Nat
  for +ah: Nat
  for +bt: Nat
  for +bd: Nat
  for +bh: Nat
  {same_peer(Locator{at, ad, ah}, Locator{bt, bd, bh}) ==
   Bool.and(Nat.is_eq(at, bt), Nat.is_eq(ad, bd)) : Bool}

law sturdyref_compares_peer_and_swiss_number:
  for +ap: Locator
  for +an: Nat
  for +bp: Locator
  for +bn: Nat
  {same_sturdyref(SturdyRef{ap, an}, SturdyRef{bp, bn}) ==
   Bool.and(same_peer(ap, bp), Nat.is_eq(an, bn)) : Bool}

# Abstract syntax after URI tokenization and Syrup type validation.
# The transport is a dot-free symbol. Nat names stand for string values,
# including the draft's Swiss string. Query maps include absence.
type Record is Data:
  PeerRecord{peer: Locator}
  SturdyRecord{ref: SturdyRef}

type Path is Data:
  NoPath{}
  SwissPath{swiss: Nat}

type Uri is Data:
  Uri{designator: Nat, transport: Nat, path: Path, query: Nat}

def render(record: Record) -> Uri:
  match record:
    case PeerRecord{Locator{t,d,h}}: Uri{d,t,NoPath{},h}
    case SturdyRecord{SturdyRef{Locator{t,d,h},s}}: Uri{d,t,SwissPath{s},h}

def parse(uri: Uri) -> Record:
  match uri:
    case Uri{d,t,NoPath{},q}: PeerRecord{Locator{t,d,q}}
    case Uri{d,t,SwissPath{s},q}: SturdyRecord{SturdyRef{Locator{t,d,q},s}}

def same_record(left: Record, right: Record) -> Bool:
  match left right:
    case PeerRecord{a} PeerRecord{b}: same_peer(a,b)
    case SturdyRecord{a} SturdyRecord{b}: same_sturdyref(a,b)
    case _ _: False{}

def rehint(uri: Uri, hints: Nat) -> Uri:
  match uri:
    case Uri{d,t,p,_}: Uri{d,t,p,hints}

law record_round_trip_preserves_routing_and_object_data:
  for +record: Record
  {parse(render(record)) == record : Record}

law changing_either_query_preserves_every_identity_decision:
  for +a: Uri
  for +b: Uri
  for +left: Nat
  for +right: Nat
  {same_record(parse(rehint(a,left)),parse(rehint(b,right))) ==
   same_record(parse(a),parse(b)) : Bool}

law a_peer_cannot_stand_in_for_any_object:
  for +a: Locator
  for +b: SturdyRef
  {same_record(PeerRecord{a},SturdyRecord{b}) == False{} : Bool}
