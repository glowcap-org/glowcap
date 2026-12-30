import Base

# The model assumes representable charges. Peer tests exercise the actual
# staging, queue reservation, and frame drain.
def admits_new(+limit: Nat, held: Nat, charge: Nat) -> Bool:
  Bool.and(Nat.is_lt(held, limit), Nat.is_le(charge, limit))

def admits_staged_replacement(limit: Nat, held: Nat, charge: Nat) -> Bool:
  Nat.is_le(charge, limit)

law new_work_cannot_start_at_or_above_the_waterline:
  for +limit: Nat
  for +excess: Nat
  for +charge: Nat
  {admits_new(limit, Nat.add(limit, excess), charge) == False{} : Bool}

# An item at the single-item ceiling is legal while the queue is still open,
# even when adding that item crosses the waterline.
law new_work_can_use_the_single_item_ceiling:
  for +held: Nat
  {admits_new(1n+held, held, 1n+held) == True{} : Bool}

law any_fitting_replacement_is_allowed_at_any_occupancy:
  for +charge: Nat
  for +headroom: Nat
  for +held: Nat
  {admits_staged_replacement(Nat.add(charge, headroom), held, charge) == True{} : Bool}

law the_item_ceiling_applies_to_new_and_staged_work:
  for +limit: Nat
  for +held: Nat
  for +excess: Nat
  {Bool.or(admits_new(limit, held, Nat.add(limit, 1n+excess)),
           admits_staged_replacement(limit, held, Nat.add(limit, 1n+excess))) == False{} : Bool}

def replace_charge(held: Nat, prior: Nat, replacement: Nat) -> Nat:
  Nat.add(replacement, Nat.sub(held, prior))

law replacement_reprices_only_the_owned_charge:
  for +prior: Nat
  for +unrelated: Nat
  for +replacement: Nat
  {replace_charge(Nat.add(prior, unrelated), prior, replacement) ==
   Nat.add(replacement, unrelated) : Nat}

# A stored resolution moves to a separate Session-retained budget.
law storing_a_resolution_excludes_its_charge_from_the_waterline:
  for +resolution: Nat
  for +unrelated: Nat
  {replace_charge(Nat.add(resolution, unrelated), resolution, 0n) == unrelated : Nat}

# A call in flight holds the queue seat of the release its caller may ask
# for later. The queue is the bytes it holds and the seats it has promised.
type Queue is Data:
  Held{bytes: Nat, seats: Nat}

def reserve_release(queue: Queue) -> Queue:
  match queue:
    case Held{bytes, seats}: Held{bytes, 1n+seats}

def reserve_releases(+calls: Nat, queue: Queue) -> Queue:
  match calls:
    case 0n: queue
    case 1n+rest: reserve_releases(rest, reserve_release(queue))

def open(limit: Nat, queue: Queue) -> Bool:
  match queue:
    case Held{bytes, seats}: Nat.is_lt(bytes, limit)

# However many calls are in flight, their reserved seats leave the queue as
# open as it was, so the input that answers them is still read.
law calls_in_flight_never_saturate_the_queue:
  for +limit: Nat
  for +bytes: Nat
  for +calls: Nat
  for +seats: Nat
  {open(limit, reserve_releases(calls, Held{bytes, seats})) == Nat.is_lt(bytes, limit) : Bool}

type Queued is Data:
  Taken{queue: Queue}
  NoSeat{}

# A release is the end of accepted work. It is queued on its seat at any
# occupancy and is charged then.
def queue_release(+queue: Queue, charge: Nat) -> Queued:
  match queue:
    case Held{bytes, 0n}: NoSeat{}
    case Held{bytes, 1n+rest}: Taken{Held{Nat.add(charge, bytes), rest}}

law a_reserved_release_is_queued_at_any_occupancy_and_charged_once:
  for +bytes: Nat
  for +seats: Nat
  for +charge: Nat
  {queue_release(reserve_release(Held{bytes, seats}), charge) ==
   Taken{Held{Nat.add(charge, bytes), seats}} : Queued}
