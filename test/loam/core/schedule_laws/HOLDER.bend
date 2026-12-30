import Base

# Which attachment of a store runs its collection schedule. A store has one
# schedule and many attachments. An embedder asks one attachment for a
# schedule, and a store near full starts its own on the attachment whose
# write heard so. Two attachments stand for any two.

type Side is Data:
  Near{}
  Far{}

def across(+side: Side) -> Side:
  match side:
    case Near{}: Far{}
    case Far{}: Near{}

def same_side(+a: Side, +b: Side) -> Bool:
  match a b:
    case Near{} Near{}: True{}
    case Near{} Far{}: False{}
    case Far{} Near{}: False{}
    case Far{} Far{}: True{}

# The store's schedule: none, its own, or one an embedder asked for, each
# with the attachment that runs it.
type Lane is Data:
  LaneFree{}
  LaneOwn{runner: Side}
  LaneAsked{runner: Side}

# An embedder asks `side` for a schedule. One an embedder already has
# refuses, and the store's own gives way.
def ask(+lane: Lane, side: Side) -> Lane:
  match lane:
    case LaneFree{}: LaneAsked{side}
    case LaneOwn{_}: LaneAsked{side}
    case LaneAsked{runner}: LaneAsked{runner}

def released(+mine: Bool, lane: Lane) -> Lane:
  match mine:
    case True{}: LaneFree{}
    case False{}: lane

def retire(+lane: Lane, +side: Side) -> Lane:
  match lane:
    case LaneFree{}: LaneFree{}
    case LaneOwn{+runner}: released(same_side(runner, side), LaneOwn{runner})
    case LaneAsked{+runner}: released(same_side(runner, side), LaneAsked{runner})

# Stop sends no further work. The holder stays until an advance finds
# the store idle, including when another attachment owns the write.
def stop(lane: Lane, side: Side, +idle: Bool) -> Lane:
  match idle:
    case False{}: lane
    case True{}: retire(lane, side)

# A write on `side` hears the store is near full. `stopped` says that side
# was told to stop and has asked for no schedule since.
def room(+lane: Lane, side: Side, +stopped: Bool) -> Lane:
  match lane:
    case LaneFree{}:
      match stopped:
        case True{}: LaneFree{}
        case False{}: LaneOwn{side}
    case LaneOwn{runner}: LaneOwn{runner}
    case LaneAsked{runner}: LaneAsked{runner}

# The attachment an embedder asked stops what it asked for, whichever
# attachment ran the store's own schedule before.
law the_attachment_asked_stops_its_schedule:
  for +runner: Side
  for +side: Side
  {stop(ask(LaneOwn{runner}, side), side, True{}) == LaneFree{} : Lane}

law the_attachment_asked_stops_a_schedule_it_was_first_to_hold:
  for +side: Side
  {stop(ask(LaneFree{}, side), side, True{}) == LaneFree{} : Lane}

# A stop or a close from any other attachment leaves the schedule running.
law another_attachment_stops_no_asked_schedule:
  for +side: Side
  {stop(LaneAsked{side}, across(side), True{}) == LaneAsked{side} : Lane}

law another_attachment_stops_no_own_schedule:
  for +side: Side
  {stop(LaneOwn{side}, across(side), True{}) == LaneOwn{side} : Lane}

# One embedder schedule at a time: a second ask changes nothing.
law a_second_ask_is_refused:
  for +runner: Side
  for +side: Side
  {ask(LaneAsked{runner}, side) == LaneAsked{runner} : Lane}

# A stopped attachment starts no collection for its store, so a close that
# still finishes a write runs no cycle. Refusing every start would satisfy
# this, so the law after it holds an attachment that was not stopped to one.
law a_stopped_attachment_starts_none:
  for +lane: Lane
  for +side: Side
  {room(stop(lane, side, True{}), side, True{}) == stop(lane, side, True{}) : Lane}

law a_store_near_full_starts_its_own:
  for +side: Side
  {room(LaneFree{}, side, False{}) == LaneOwn{side} : Lane}

law a_busy_stop_holds_the_lane:
  for +lane: Lane
  for +side: Side
  {stop(lane, side, False{}) == lane : Lane}

law a_stopped_holder_releases_on_the_first_idle_advance:
  for +side: Side
  {stop(stop(LaneAsked{side}, side, False{}), side, True{}) == LaneFree{} : Lane}
