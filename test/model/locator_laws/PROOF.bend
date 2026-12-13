import Base
import ./LAWS.bend as L

def L.rendering_places_the_transport_after_the_designator_and_only_objects_have_paths(t, d, h, s): {==}

def L.record_round_trip_preserves_routing_and_object_data(record):
  match record:
    case L.PeerRecord{L.Locator{_, _, _}}: {==}
    case L.SturdyRecord{L.SturdyRef{L.Locator{_, _, _}, _}}: {==}

law peer_path_keeps_the_location_decision:
  for +same: Bool
  {same == Bool.and(same, True{}) : Bool}

def peer_path_keeps_the_location_decision(same):
  match same:
    case False{}: {==}
    case True{}: {==}

law different_roles_never_match:
  for +same: Bool
  {False{} == Bool.and(same, False{}) : Bool}

def different_roles_never_match(same):
  match same:
    case False{}: {==}
    case True{}: {==}

def L.parsed_identity_depends_on_transport_designator_and_object_path_alone(ad, at, ap, aq, bd, bt, bp, bq):
  match ap bp:
    case L.NoPath{} L.NoPath{}:
      peer_path_keeps_the_location_decision(Bool.and(Nat.is_eq(at, bt), Nat.is_eq(ad, bd)))
    case L.SwissPath{_} L.NoPath{}:
      different_roles_never_match(Bool.and(Nat.is_eq(at, bt), Nat.is_eq(ad, bd)))
    case L.NoPath{} L.SwissPath{_}:
      different_roles_never_match(Bool.and(Nat.is_eq(at, bt), Nat.is_eq(ad, bd)))
    case L.SwissPath{_} L.SwissPath{_}: {==}
