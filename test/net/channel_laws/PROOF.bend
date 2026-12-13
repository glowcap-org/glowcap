import Base
import ./LAWS.bend as L

def L.only_participants_can_supply_frames_and_order_is_preserved(requests,k):
  match requests k:
    case Nil{} 0n: {==}
    case Nil{} 1n+_: {==}
    case L.ChannelEnd{} <> _ 0n: {==}
    case L.ChannelEnd{} <> _ 1n+_: {==}
    case L.Outsider{_} <> rest 0n: L.only_participants_can_supply_frames_and_order_is_preserved(rest,0n)
    case L.Outsider{_} <> rest 1n+x: L.only_participants_can_supply_frames_and_order_is_preserved(rest,1n+x)
    case L.Participant{_} <> _ 0n: {==}
    case L.Participant{frame} <> rest 1n+x:
      %L.only_participants_can_supply_frames_and_order_is_preserved(rest,x) : {
        frame <> L.deliver(rest,x) == frame <> _ : List<&2, Nat>}
      {==}

law full_prefix:
  for +frames: List<&2, Nat>
  {L.prefix(frames,L.length(frames)) == frames : List<&2, Nat>}

def full_prefix(frames):
  match frames:
    case Nil{}: {==}
    case x <> rest:
      %full_prefix(rest) : {x <> L.prefix(rest,L.length(rest)) == x <> _ : List<&2, Nat>}
      {==}

def L.enough_opportunities_deliver_every_accepted_frame(requests):
  +frames = L.accepted(requests)
  Equal.trans(List<&2, Nat>,L.deliver(requests,L.length(frames)),L.prefix(frames,L.length(frames)),frames,
    L.only_participants_can_supply_frames_and_order_is_preserved(requests,L.length(frames)),full_prefix(frames))

def L.an_outsider_cannot_insert_or_consume_a_delivery(frame,requests,k):
  match k:
    case 0n: {==}
    case 1n+_: {==}

def L.nothing_after_close_enters_the_stream(later,k):
  match k:
    case 0n: {==}
    case 1n+_: {==}

def L.onion_uses_the_service_id_and_fixed_port_independent_of_hints(service,hints): {==}
