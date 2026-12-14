import Base
import ./ADMISSION.bend as A
import ./SESSION.bend as S

def S.bot_session_identity_is_independent_of_its_route(grant, from, to):
  {==}

def S.conversation_scope_uses_its_own_route_key(grant, route):
  {==}

def S.enabling_sharing_uses_a_grant_key(grant, route):
  {==}

def S.a_replacement_grant_does_not_resume_the_old_agent(grant, saved_grant, id, distinct):
  Equal.cong(Bool, S.Resume, matches => S.resume(matches, id), Nat.is_eq(grant, saved_grant), False{}, distinct)

def S.a_shared_startup_crash_keeps_the_saved_session(provider):
  {==}

def S.shared_session_loss_is_reported_before_a_new_turn(provider):
  {==}

def S.a_failed_conversation_resume_can_retry_fresh(provider):
  {==}

def S.a_shared_resume_mismatch_reports_the_failure_and_keeps_the_saved_id(provider):
  {==}

def S.a_later_provider_id_cannot_reopen_a_mismatched_process(provider, actual, later, distinct):
  Equal.cong(Bool, S.ResumeGate, same => S.reported_id(S.checked_id(same), provider, later),
    Nat.is_eq(provider, actual), False{}, distinct)

def S.unconfirmed_work_ends_the_resuming_process(provider):
  {==}

def S.a_busy_agent_keeps_its_current_turn(id, held, owner, next, token):
  {==}

def S.changing_routes_keeps_the_provider_identity(agent, next, token):
  {==}

def S.a_stale_token_cannot_publish(id, held, owner, token, route, stale):
  Equal.cong(Bool, Bool, accepts => Bool.and(accepts, Nat.is_eq(route, held)),
    Nat.is_eq(token, owner), False{}, stale)

law and_false:
  for +condition: Bool
  {Bool.and(condition, False{}) == False{} : Bool}

def and_false(condition):
  match condition:
    case False{}: {==}
    case True{}: {==}

def S.a_turn_cannot_publish_on_another_routes_view(id, held, owner, route, distinct):
  +owns = Nat.is_eq(owner, owner)
  Equal.trans(Bool, Bool.and(owns, Nat.is_eq(route, held)), Bool.and(owns, False{}), False{},
    Equal.cong(Bool, Bool, audience => Bool.and(owns, audience), Nat.is_eq(route, held), False{}, distinct),
    and_false(owns))

def S.restart_discards_turn_authority(agent, owner, route):
  {==}

def S.stop_prevents_an_old_turn_effect_before_the_worker_exits(id, held, owner):
  {==}

def S.a_stopping_worker_cannot_take_another_turn(id, next, token):
  {==}

law reflexive:
  for +id: Nat
  {Nat.is_eq(id, id) == True{} : Bool}

def reflexive(id):
  match id:
    case 0n: {==}
    case 1n+tail: reflexive(tail)

def S.a_current_turn_can_publish_to_its_own_view(id, held, owner):
  Equal.trans(Bool,
    Bool.and(Nat.is_eq(owner, owner), Nat.is_eq(held, held)),
    Nat.is_eq(held, held),
    True{},
    Equal.cong(Bool, Bool, token => Bool.and(token, Nat.is_eq(held, held)),
      Nat.is_eq(owner, owner), True{}, reflexive(owner)),
    reflexive(held))

def A.busy_checks_preserve_the_next_decision_and_record_the_wait(budgets,waited,left,tail):
  match budgets:
    case Nil{}: {==}
    case next <> rest: A.busy_checks_preserve_the_next_decision_and_record_the_wait(rest,True{},next,tail)

def A.host_shutdown_wins_over_every_other_observation(waited,called_off,left,free,tail):
  match tail:
    case Nil{}: {==}
    case _ <> rest: A.host_shutdown_wins_over_every_other_observation(waited,called_off,left,free,rest)

def A.a_durable_stop_wins_even_at_unlock_or_expiry(waited,left,free,tail):
  match tail:
    case Nil{}: {==}
    case _ <> rest: A.a_durable_stop_wins_even_at_unlock_or_expiry(waited,left,free,rest)

def A.expiry_preserves_whether_the_provider_was_busy(waited,free,tail):
  match tail:
    case Nil{}: {==}
    case _ <> rest: A.expiry_preserves_whether_the_provider_was_busy(waited,free,rest)

def A.an_eligible_turn_takes_the_lease_when_available(waited,left,tail):
  match tail:
    case Nil{}: {==}
    case _ <> rest: A.an_eligible_turn_takes_the_lease_when_available(waited,left,rest)

def S.withdrawing_a_queued_turn_leaves_the_current_agent_alone(agent,route,token,left,free,tail):
  Equal.cong(A.Admission,S.Agent,result => S.offer(agent,result,route,token),
    A.decide(A.Seen{False{},True{},left,free} <> tail,A.Checking{True{}}),A.CalledOff{},
    A.a_durable_stop_wins_even_at_unlock_or_expiry(True{},left,free,tail))

def S.a_waiting_turn_can_start_when_the_provider_is_idle(id,route,token,left):
  {==}

def S.the_first_prompt_requires_a_saved_id(provider, persisted):
  match persisted:
    case True{}: {==}
    case False{}: {==}

def S.a_late_save_receipt_does_not_reopen_a_stopped_thread(provider):
  {==}

def S.first_inbox_installation_preserves_an_existing_posting_route(inbox):
  {==}

def S.callback_installation_never_admits_a_different_outbound_route(prior, now):
  {==}

def S.a_replacement_inbox_is_not_the_admitted_posting_route(old, new, distinct):
  distinct

def S.a_call_acts_only_when_every_fact_holds(offered, listed_current, live, called_off):
  match offered:
    case True{}:
      match listed_current:
        case True{}:
          match live:
            case True{}:
              match called_off:
                case True{}: {==}
                case False{}: {==}
            case False{}:
              match called_off:
                case True{}: {==}
                case False{}: {==}
        case False{}:
          match live:
            case True{}:
              match called_off:
                case True{}: {==}
                case False{}: {==}
            case False{}:
              match called_off:
                case True{}: {==}
                case False{}: {==}
    case False{}:
      match listed_current:
        case True{}:
          match live:
            case True{}:
              match called_off:
                case True{}: {==}
                case False{}: {==}
            case False{}:
              match called_off:
                case True{}: {==}
                case False{}: {==}
        case False{}:
          match live:
            case True{}:
              match called_off:
                case True{}: {==}
                case False{}: {==}
            case False{}:
              match called_off:
                case True{}: {==}
                case False{}: {==}

def S.only_a_gone_turn_reads_as_no_turn(offered, listed_current, live, called_off):
  match offered:
    case True{}:
      match listed_current:
        case True{}:
          match live:
            case True{}:
              match called_off:
                case True{}: {==}
                case False{}: {==}
            case False{}:
              match called_off:
                case True{}: {==}
                case False{}: {==}
        case False{}:
          match live:
            case True{}:
              match called_off:
                case True{}: {==}
                case False{}: {==}
            case False{}:
              match called_off:
                case True{}: {==}
                case False{}: {==}
    case False{}:
      match listed_current:
        case True{}:
          match live:
            case True{}:
              match called_off:
                case True{}: {==}
                case False{}: {==}
            case False{}:
              match called_off:
                case True{}: {==}
                case False{}: {==}
        case False{}:
          match live:
            case True{}:
              match called_off:
                case True{}: {==}
                case False{}: {==}
            case False{}:
              match called_off:
                case True{}: {==}
                case False{}: {==}

def S.only_a_live_turn_with_an_old_list_reads_as_earlier(offered, listed_current, live, called_off):
  match offered:
    case True{}:
      match listed_current:
        case True{}:
          match live:
            case True{}:
              match called_off:
                case True{}: {==}
                case False{}: {==}
            case False{}:
              match called_off:
                case True{}: {==}
                case False{}: {==}
        case False{}:
          match live:
            case True{}:
              match called_off:
                case True{}: {==}
                case False{}: {==}
            case False{}:
              match called_off:
                case True{}: {==}
                case False{}: {==}
    case False{}:
      match listed_current:
        case True{}:
          match live:
            case True{}:
              match called_off:
                case True{}: {==}
                case False{}: {==}
            case False{}:
              match called_off:
                case True{}: {==}
                case False{}: {==}
        case False{}:
          match live:
            case True{}:
              match called_off:
                case True{}: {==}
                case False{}: {==}
            case False{}:
              match called_off:
                case True{}: {==}
                case False{}: {==}

def S.a_current_listed_running_call_is_accepted():
  {==}

def S.a_stopped_turn_is_refused_as_called_off():
  {==}
