import Base
import ./HOLDER.bend as H

def H.the_attachment_asked_stops_its_schedule(runner, side):
  match side:
    case H.Near{}: {==}
    case H.Far{}: {==}

def H.the_attachment_asked_stops_a_schedule_it_was_first_to_hold(side):
  match side:
    case H.Near{}: {==}
    case H.Far{}: {==}

def H.another_attachment_stops_no_asked_schedule(side):
  match side:
    case H.Near{}: {==}
    case H.Far{}: {==}

def H.another_attachment_stops_no_own_schedule(side):
  match side:
    case H.Near{}: {==}
    case H.Far{}: {==}

def H.a_second_ask_is_refused(runner, side): {==}

def H.a_stopped_attachment_starts_none(lane, side):
  match lane:
    case H.LaneFree{}: {==}
    case H.LaneOwn{runner}:
      match runner:
        case H.Near{}:
          match side:
            case H.Near{}: {==}
            case H.Far{}: {==}
        case H.Far{}:
          match side:
            case H.Near{}: {==}
            case H.Far{}: {==}
    case H.LaneAsked{runner}:
      match runner:
        case H.Near{}:
          match side:
            case H.Near{}: {==}
            case H.Far{}: {==}
        case H.Far{}:
          match side:
            case H.Near{}: {==}
            case H.Far{}: {==}

def H.a_store_near_full_starts_its_own(side): {==}

def H.a_busy_stop_holds_the_lane(lane, side): {==}

def H.a_stopped_holder_releases_on_the_first_idle_advance(side):
  match side:
    case H.Near{}: {==}
    case H.Far{}: {==}
