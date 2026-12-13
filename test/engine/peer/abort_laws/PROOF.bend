import Base
import ./LAWS.bend as L

def L.abort_breaks_pending_with_its_cause(cause): {==}

def L.abort_preserves_a_result_already_observed(cause, outcome): {==}

def L.closed_is_terminal(events, outcome):
  match events:
    case Nil{}: {==}
    case event <> rest: L.closed_is_terminal(rest, outcome)

def L.no_delivery_after_abort(events, cause, promise):
  match promise:
    case L.Pending{}:
      %L.closed_is_terminal(events, L.Broken{cause}) : {
        L.session_allows_delivery(L.run(events, L.Closed{L.Broken{cause}})) == L.session_allows_delivery(_) : Bool}
      {==}
    case L.Settled{outcome}:
      %L.closed_is_terminal(events, outcome) : {
        L.session_allows_delivery(L.run(events, L.Closed{outcome})) == L.session_allows_delivery(_) : Bool}
      {==}

def L.open_admits_delivery(promise): {==}
