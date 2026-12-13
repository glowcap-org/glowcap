import Base
import ./LAWS.bend as L

def L.peer_compares_transport_and_designator(at, ad, ah, bt, bd, bh): {==}

def L.sturdyref_compares_peer_and_swiss_number(ap, an, bp, bn): {==}

def L.record_round_trip_preserves_routing_and_object_data(record):
  match record:
    case L.PeerRecord{L.Locator{_,_,_}}: {==}
    case L.SturdyRecord{L.SturdyRef{L.Locator{_,_,_},_}}: {==}

def L.changing_either_query_preserves_every_identity_decision(a,b,left,right):
  match a b:
    case L.Uri{_,_,L.NoPath{},_} L.Uri{_,_,L.NoPath{},_}: {==}
    case L.Uri{_,_,L.SwissPath{_},_} L.Uri{_,_,L.NoPath{},_}: {==}
    case L.Uri{_,_,L.NoPath{},_} L.Uri{_,_,L.SwissPath{_},_}: {==}
    case L.Uri{_,_,L.SwissPath{_},_} L.Uri{_,_,L.SwissPath{_},_}: {==}

def L.a_peer_cannot_stand_in_for_any_object(a,b): {==}
