import Base

# Pinned Locators draft, "peer Locator" and "Sturdyref Locator".
# Naturals stand for equality-preserving names and opaque hint maps.
# URI/Syrup parsing, routing, and signed-record equality are separate.
type Locator is Data:
  Locator{transport: Nat, designator: Nat, hints: Nat}

type SturdyRef is Data:
  SturdyRef{peer: Locator, swiss: Nat}

def same_peer(a: Locator, b: Locator) -> Bool:
  match a b:
    case Locator{at, ad, _} Locator{bt, bd, _}:
      Bool.and(Nat.is_eq(at, bt), Nat.is_eq(ad, bd))

def same_sturdyref(a: SturdyRef, b: SturdyRef) -> Bool:
  match a b:
    case SturdyRef{ap, an} SturdyRef{bp, bn}:
      Bool.and(same_peer(ap, bp), Nat.is_eq(an, bn))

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
    case PeerRecord{Locator{t, d, h}}: Uri{d, t, NoPath{}, h}
    case SturdyRecord{SturdyRef{Locator{t, d, h}, s}}: Uri{d, t, SwissPath{s}, h}

def parse(uri: Uri) -> Record:
  match uri:
    case Uri{d, t, NoPath{}, q}: PeerRecord{Locator{t, d, q}}
    case Uri{d, t, SwissPath{s}, q}: SturdyRecord{SturdyRef{Locator{t, d, q}, s}}

def same_record(left: Record, right: Record) -> Bool:
  match left right:
    case PeerRecord{a} PeerRecord{b}: same_peer(a, b)
    case SturdyRecord{a} SturdyRecord{b}: same_sturdyref(a, b)
    case _ _: False{}

# Check the component order independently of parse. A renderer and parser
# that both swap designator and transport would still round-trip.
law rendering_places_the_transport_after_the_designator_and_only_objects_have_paths:
  for +t: Nat
  for +d: Nat
  for +h: Nat
  for +s: Nat
  {[render(PeerRecord{Locator{t, d, h}}), render(SturdyRecord{SturdyRef{Locator{t, d, h}, s}})] ==
    [Uri{d, t, NoPath{}, h}, Uri{d, t, SwissPath{s}, h}] : List<&2, Uri>}

law record_round_trip_preserves_routing_and_object_data:
  for +record: Record
  {parse(render(record)) == record : Record}

def same_path(left: Path, right: Path) -> Bool:
  match left right:
    case NoPath{} NoPath{}: True{}
    case SwissPath{a} SwissPath{b}: Nat.is_eq(a, b)
    case _ _: False{}

# Both queries vary independently. Even a peer at the exact location of
# an object cannot stand in for the object, in either argument position.
law parsed_identity_depends_on_transport_designator_and_object_path_alone:
  for +ad: Nat
  for +at: Nat
  for +ap: Path
  for +aq: Nat
  for +bd: Nat
  for +bt: Nat
  for +bp: Path
  for +bq: Nat
  {same_record(parse(Uri{ad, at, ap, aq}), parse(Uri{bd, bt, bp, bq})) ==
    Bool.and(Bool.and(Nat.is_eq(at, bt), Nat.is_eq(ad, bd)), same_path(ap, bp)) : Bool}
