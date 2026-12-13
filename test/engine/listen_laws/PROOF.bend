import Base
import ./LAWS.bend as L

def L.local_alias_waits(mode, promise): {==}

def L.shortening_discards_settling_only(promise): {==}

def L.shortening_notifies_shortening_and_either(promise): {==}

def L.terminal_result_notifies_settling_and_either(outcome): {==}

def L.terminal_result_discards_shortening_only(outcome): {==}

def L.finished_listeners_stay_finished(history, result):
  match history:
    case Nil{}: {==}
    case event <> rest: L.finished_listeners_stay_finished(rest, result)

def L.admission_is_exactly_the_set_of_unclaimed_modes(state):
  match state:
    case L.NoShortening{}: {==}
    case L.ShorteningSent{True{}}: {==}
    case L.ShorteningSent{False{}}: {==}

def L.later_requests_see_only_the_claims_taken_by_an_admitted_mode(state,mode,later):
  match state mode:
    case L.NoShortening{} L.Either{}: {==}
    case L.NoShortening{} L.SettlingOnly{}: {==}
    case L.NoShortening{} L.ShorteningOnly{}: {==}
    case L.ShorteningSent{True{}} L.Either{}: {==}
    case L.ShorteningSent{True{}} L.SettlingOnly{}: {==}
    case L.ShorteningSent{True{}} L.ShorteningOnly{}: {==}
    case L.ShorteningSent{False{}} L.Either{}: {==}
    case L.ShorteningSent{False{}} L.SettlingOnly{}: {==}
    case L.ShorteningSent{False{}} L.ShorteningOnly{}: {==}

def L.releasing_settlement_never_rearms_shortening(live,later): {==}

def L.sent_shortening_survives_all_later_requests(history, settling):
  match history:
    case Nil{}: {==}
    case L.EndSettling{} <> rest: L.sent_shortening_survives_all_later_requests(rest, False{})
    case L.RequestListen{mode} <> rest:
      match mode settling:
        case L.SettlingOnly{} False{}: L.sent_shortening_survives_all_later_requests(rest, True{})
        case L.ShorteningOnly{} False{}: L.sent_shortening_survives_all_later_requests(rest, False{})
        case L.Either{} False{}: L.sent_shortening_survives_all_later_requests(rest, False{})
        case L.SettlingOnly{} True{}: L.sent_shortening_survives_all_later_requests(rest, True{})
        case L.ShorteningOnly{} True{}: L.sent_shortening_survives_all_later_requests(rest, True{})
        case L.Either{} True{}: L.sent_shortening_survives_all_later_requests(rest, True{})

def L.cancelling_a_prepared_listen_is_invisible_to_every_continuation(prior, mode, later):
  match prior mode:
    case L.NoShortening{} L.ShorteningOnly{}: {==}
    case L.NoShortening{} L.SettlingOnly{}: {==}
    case L.NoShortening{} L.Either{}: {==}
    case L.ShorteningSent{False{}} L.SettlingOnly{}: {==}
    case L.ShorteningSent{True{}} L.SettlingOnly{}: {==}
    case L.ShorteningSent{_} L.ShorteningOnly{}: {==}
    case L.ShorteningSent{_} L.Either{}: {==}
