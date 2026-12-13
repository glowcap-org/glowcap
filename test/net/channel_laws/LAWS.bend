import Base

# One direction of a netlayer session. The opposite direction is independent.
# Frame identities are opaque. Participant attribution comes from the provider.
type Attempt is Data:
  Participant{frame: Nat}
  Outsider{frame: Nat}
  ChannelEnd{}

def accepted(requests: List<&2, Attempt>) -> List<&2, Nat>:
  match requests:
    case Nil{}: Nil{}
    case Participant{x} <> rest: x <> accepted(rest)
    case Outsider{_} <> rest: accepted(rest)
    case ChannelEnd{} <> _: Nil{}

# The trace ends after a finite number of delivery opportunities. Continued
# service is a premise. No liveness follows from a silent provider.
def emit(opportunities: Nat, requests: List<&2, Attempt>) -> List<&2, Nat>:
  match opportunities requests:
    case 0n _: Nil{}
    case 1n+_ Nil{}: Nil{}
    case 1n+_ ChannelEnd{} <> _: Nil{}
    case 1n+k Outsider{_} <> rest: emit(1n+k, rest)
    case 1n+k Participant{x} <> rest: x <> emit(k,rest)

def take_frames(limit: Nat, frames: List<&2, Nat>) -> List<&2, Nat>:
  match limit frames:
    case 0n _: Nil{}
    case 1n+_ Nil{}: Nil{}
    case 1n+k frame <> rest: frame <> take_frames(k,rest)

def deliver(requests: List<&2, Attempt>, opportunities: Nat) -> List<&2, Nat>:
  emit(opportunities,requests)

def prefix(frames: List<&2, Nat>, limit: Nat) -> List<&2, Nat>:
  take_frames(limit,frames)

def length(frames: List<&2, Nat>) -> Nat:
  match frames:
    case Nil{}: 0n
    case _ <> rest: 1n+length(rest)

law only_participants_can_supply_frames_and_order_is_preserved:
  for +requests: List<&2, Attempt>
  for +k: Nat
  {deliver(requests,k) == prefix(accepted(requests),k) : List<&2, Nat>}

law enough_opportunities_deliver_every_accepted_frame:
  for +requests: List<&2, Attempt>
  {deliver(requests,length(accepted(requests))) == accepted(requests) : List<&2, Nat>}

law an_outsider_cannot_insert_or_consume_a_delivery:
  for +frame: Nat
  for +requests: List<&2, Attempt>
  for +k: Nat
  {deliver(Outsider{frame} <> requests,k) == deliver(requests,k) : List<&2, Nat>}

law nothing_after_close_enters_the_stream:
  for +later: List<&2, Attempt>
  for +k: Nat
  {deliver(ChannelEnd{} <> later,k) == Nil{} : List<&2, Nat>}

# Onion service IDs are opaque and the netlayer supplies no routing hints.
type Endpoint is Data:
  OnionV3{designator: Nat, port: Nat}

def endpoint(service_id: Nat, hints: List<&2, Nat>) -> Endpoint:
  OnionV3{service_id,9045n}

law onion_uses_the_service_id_and_fixed_port_independent_of_hints:
  for +service: Nat
  for +hints: List<&2, Nat>
  {endpoint(service,hints) == OnionV3{service,9045n} : Endpoint}
