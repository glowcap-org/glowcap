import Base
import ./ADMISSION.bend as A

# Route identities include the audience, grant and opening. Invocation
# tokens are fresh for each run, including retries after a restart. This
# models routing local effects and Rooms views. A provider retains its own
# context across turns, including what it was shown in different routes.
type Mode is Data:
  Conversation{}
  Bot{}

type Key is Data:
  ByRoute{route: Nat}
  ByBot{grant: Nat}

type Resume is Data:
  Fresh{}
  Continue{provider: Nat}

type Agent is Data:
  Idle{provider: Nat}
  Active{provider: Nat, route: Nat, token: Nat}
  Stopping{provider: Nat}

def key(mode: Mode, grant: Nat, route: Nat) -> Key:
  match mode:
    case Conversation{}: ByRoute{route}
    case Bot{}: ByBot{grant}

def resume(matches: Bool, id: Nat) -> Resume:
  match matches:
    case True{}: Continue{id}
    case False{}: Fresh{}

# Shared prompts can depend on work done in another place. A failed resume
# cannot turn the same prompt into fresh work. Only confirmed loss retires
# the saved ID, and the requester decides what to send on the next turn.
type Failure is Data:
  StartupCrash{}
  SessionMissing{}
  SessionMismatch{}

type Recovery is Data:
  RetrySame{provider: Nat}
  ReportLost{}
  ReportMismatch{provider: Nat}
  RetryFresh{}

def after_failed_resume(mode: Mode, failure: Failure, provider: Nat) -> Recovery:
  match mode:
    case Conversation{}:
      match failure:
        case StartupCrash{}: RetryFresh{}
        case SessionMissing{}: RetryFresh{}
        case SessionMismatch{}: ReportLost{}
    case Bot{}:
      match failure:
        case StartupCrash{}: RetrySame{provider}
        case SessionMissing{}: ReportLost{}
        case SessionMismatch{}: ReportMismatch{provider}

type ResumeGate is Data:
  Awaiting{}
  Reading{}
  Fenced{}

def checked_id(same: Bool) -> ResumeGate:
  match same:
    case True{}: Reading{}
    case False{}: Fenced{}

def reported_id(gate: ResumeGate, provider: Nat, actual: Nat) -> ResumeGate:
  match gate:
    case Awaiting{}: checked_id(Nat.is_eq(provider, actual))
    case Reading{}: checked_id(Nat.is_eq(provider, actual))
    case Fenced{}: Fenced{}

def resumed_work(gate: ResumeGate) -> ResumeGate:
  match gate:
    case Awaiting{}: Fenced{}
    case Reading{}: Reading{}
    case Fenced{}: Fenced{}

def provider(agent: Agent) -> Nat:
  match agent:
    case Idle{id}: id
    case Active{id, _, _}: id
    case Stopping{id}: id

def admit(agent: Agent, route: Nat, token: Nat) -> Agent:
  match agent:
    case Idle{id}: Active{id, route, token}
    case Active{id, held, owner}: Active{id, held, owner}
    case Stopping{id}: Stopping{id}

def stop(agent: Agent) -> Agent:
  match agent:
    case Idle{id}: Idle{id}
    case Active{id, _, _}: Stopping{id}
    case Stopping{id}: Stopping{id}

def restart(agent: Agent) -> Agent:
  Idle{provider(agent)}

def publishes(agent: Agent, token: Nat, route: Nat) -> Bool:
  match agent:
    case Idle{_}: False{}
    case Active{_, audience, owner}: Bool.and(Nat.is_eq(token, owner), Nat.is_eq(route, audience))
    case Stopping{_}: False{}

law bot_session_identity_is_independent_of_its_route:
  for +grant: Nat
  for +from: Nat
  for +to: Nat
  {key(Bot{}, grant, from) == key(Bot{}, grant, to) : Key}

law conversation_scope_uses_its_own_route_key:
  for +grant: Nat
  for +route: Nat
  {key(Conversation{}, grant, route) == ByRoute{route} : Key}

law enabling_sharing_uses_a_grant_key:
  for +grant: Nat
  for +route: Nat
  {key(Bot{}, grant, route) == ByBot{grant} : Key}

law a_replacement_grant_does_not_resume_the_old_agent:
  for +grant: Nat
  for +saved_grant: Nat
  for +id: Nat
  for distinct: {Nat.is_eq(grant, saved_grant) == False{} : Bool}
  {resume(Nat.is_eq(grant, saved_grant), id) == Fresh{} : Resume}

law a_shared_startup_crash_keeps_the_saved_session:
  for +provider: Nat
  {after_failed_resume(Bot{}, StartupCrash{}, provider) == RetrySame{provider} : Recovery}

law shared_session_loss_is_reported_before_a_new_turn:
  for +provider: Nat
  {after_failed_resume(Bot{}, SessionMissing{}, provider) == ReportLost{} : Recovery}

law a_failed_conversation_resume_can_retry_fresh:
  for +provider: Nat
  {after_failed_resume(Conversation{}, SessionMissing{}, provider) == RetryFresh{} : Recovery}

law a_shared_resume_mismatch_reports_the_failure_and_keeps_the_saved_id:
  for +provider: Nat
  {after_failed_resume(Bot{}, SessionMismatch{}, provider) == ReportMismatch{provider} : Recovery}

law a_later_provider_id_cannot_reopen_a_mismatched_process:
  for +provider: Nat
  for +actual: Nat
  for +later: Nat
  for distinct: {Nat.is_eq(provider, actual) == False{} : Bool}
  {reported_id(reported_id(Reading{}, provider, actual), provider, later) == Fenced{} : ResumeGate}

law unconfirmed_work_ends_the_resuming_process:
  for +provider: Nat
  {reported_id(resumed_work(Awaiting{}), provider, provider) == Fenced{} : ResumeGate}

law a_busy_agent_keeps_its_current_turn:
  for +id: Nat
  for +held: Nat
  for +owner: Nat
  for +next: Nat
  for +token: Nat
  {admit(Active{id, held, owner}, next, token) == Active{id, held, owner} : Agent}

law changing_routes_keeps_the_provider_identity:
  for +agent: Agent
  for +next: Nat
  for +token: Nat
  {provider(admit(restart(agent), next, token)) == provider(agent) : Nat}

law a_stale_token_cannot_publish:
  for +id: Nat
  for +held: Nat
  for +owner: Nat
  for +token: Nat
  for +route: Nat
  for stale: {Nat.is_eq(token, owner) == False{} : Bool}
  {publishes(Active{id, held, owner}, token, route) == False{} : Bool}

law a_turn_cannot_publish_on_another_routes_view:
  for +id: Nat
  for +held: Nat
  for +owner: Nat
  for +route: Nat
  for distinct: {Nat.is_eq(route, held) == False{} : Bool}
  {publishes(Active{id, held, owner}, owner, route) == False{} : Bool}

law restart_discards_turn_authority:
  for +agent: Agent
  for +owner: Nat
  for +route: Nat
  {publishes(restart(agent), owner, route) == False{} : Bool}

law stop_prevents_an_old_turn_effect_before_the_worker_exits:
  for +id: Nat
  for +held: Nat
  for +owner: Nat
  {publishes(stop(Active{id, held, owner}), owner, held) == False{} : Bool}

law a_stopping_worker_cannot_take_another_turn:
  for +id: Nat
  for +next: Nat
  for +token: Nat
  {admit(Stopping{id}, next, token) == Stopping{id} : Agent}

law a_current_turn_can_publish_to_its_own_view:
  for +id: Nat
  for +held: Nat
  for +owner: Nat
  {publishes(Active{id, held, owner}, owner, held) == True{} : Bool}

# Only a granted lease can transfer turn authority. Withdrawing the
# waiter cannot interrupt a worker already running on another route.
def offer(agent: Agent, decision: A.Admission, route: Nat, token: Nat) -> Agent:
  match decision:
    case A.Granted{}: admit(agent,route,token)
    case _: agent

law withdrawing_a_queued_turn_leaves_the_current_agent_alone:
  for +agent: Agent
  for +route: Nat
  for +token: Nat
  for +left: Nat
  for +free: Bool
  for +tail: List<&2, A.Check>
  {offer(agent,A.decide(A.Seen{False{},True{},left,free} <> tail,A.Checking{True{}}),route,token) ==
    agent : Agent}

law a_waiting_turn_can_start_when_the_provider_is_idle:
  for +id: Nat
  for +route: Nat
  for +token: Nat
  for +left: Nat
  {offer(Idle{id},A.check(True{},A.Seen{False{},False{},1n+left,True{}}),route,token) ==
    Active{id,route,token} : Agent}

# A new threaded provider opens before it receives the first prompt.
# The turn releases that prompt only after accepting and saving its ID.
type Opening is Data:
  Pending{}
  Saved{provider: Nat}
  Closed{}

def settle_opening(opening: Opening, provider: Nat, persisted: Bool) -> Opening:
  match opening:
    case Pending{}:
      match persisted:
        case True{}: Saved{provider}
        case False{}: Closed{}
    case Saved{id}: Saved{id}
    case Closed{}: Closed{}

def can_prompt(opening: Opening) -> Bool:
  match opening:
    case Pending{}: False{}
    case Saved{_}: True{}
    case Closed{}: False{}

law the_first_prompt_requires_a_saved_id:
  for +provider: Nat
  for +persisted: Bool
  {can_prompt(settle_opening(Pending{}, provider, persisted)) == persisted : Bool}

law a_late_save_receipt_does_not_reopen_a_stopped_thread:
  for +provider: Nat
  {can_prompt(settle_opening(Closed{}, provider, True{})) == False{} : Bool}

type Inbox is Data:
  Uninstalled{}
  Installed{id: Nat}

def same_posting_route(same_outbound: Bool, admitted: Inbox, current: Inbox) -> Bool:
  match same_outbound:
    case False{}: False{}
    case True{}:
      match admitted:
        case Uninstalled{}: True{}
        case Installed{previous}:
          match current:
            case Uninstalled{}: False{}
            case Installed{now}: Nat.is_eq(previous, now)

law first_inbox_installation_preserves_an_existing_posting_route:
  for +inbox: Nat
  {same_posting_route(True{}, Uninstalled{}, Installed{inbox}) == True{} : Bool}

law callback_installation_never_admits_a_different_outbound_route:
  for +prior: Inbox
  for +now: Inbox
  {same_posting_route(False{}, prior, now) == False{} : Bool}

law a_replacement_inbox_is_not_the_admitted_posting_route:
  for +old: Nat
  for +new: Nat
  for distinct: {Nat.is_eq(old, new) == False{} : Bool}
  {same_posting_route(True{}, Installed{old}, Installed{new}) == False{} : Bool}

# A listed tool is only an offer. The tool route does not use a route token,
# and a call names no turn. The server remembers the generation it last
# listed, and it decides from the turn file and the ledger at the moment of
# the call. The facts are whether the turn lists the tool, whether the
# generation this server listed equals the turn file's, whether the serving
# process still holds the live turn, and whether the turn was called off. A
# call from a client that missed a list change, a dead turn, or a stopped turn
# never acts. `admit` in act/tools.rs decides the first three, and
# `Standing` in the ledger the last. Each verdict has its own refusal line.
# The first three have an exhaustive Rust witness over this table in
# act/tools.rs, and the called-off fact has its witness in the ledger test
# `a_called_off_turn_admits_no_further_action`.
type Facts is Data:
  Seen{offered: Bool, listed_current: Bool, live: Bool, called_off: Bool}

type Verdict is Data:
  Accepted{}
  NoTurn{}
  Earlier{}
  NotOffered{}
  CalledOff{}

def route(facts: Facts) -> Verdict:
  match facts:
    case Seen{_, _, False{}, _}: NoTurn{}
    case Seen{_, False{}, True{}, _}: Earlier{}
    case Seen{False{}, True{}, True{}, _}: NotOffered{}
    case Seen{True{}, True{}, True{}, True{}}: CalledOff{}
    case Seen{True{}, True{}, True{}, False{}}: Accepted{}

def acts(verdict: Verdict) -> Bool:
  match verdict:
    case Accepted{}: True{}
    case NoTurn{}: False{}
    case Earlier{}: False{}
    case NotOffered{}: False{}
    case CalledOff{}: False{}

def no_turn(verdict: Verdict) -> Bool:
  match verdict:
    case NoTurn{}: True{}
    case Accepted{}: False{}
    case Earlier{}: False{}
    case NotOffered{}: False{}
    case CalledOff{}: False{}

def earlier(verdict: Verdict) -> Bool:
  match verdict:
    case Earlier{}: True{}
    case Accepted{}: False{}
    case NoTurn{}: False{}
    case NotOffered{}: False{}
    case CalledOff{}: False{}

# Every fact must hold, so no single stale or withdrawn fact can be outvoted.
law a_call_acts_only_when_every_fact_holds:
  for +offered: Bool
  for +listed_current: Bool
  for +live: Bool
  for +called_off: Bool
  {acts(route(Seen{offered,listed_current,live,called_off})) ==
    Bool.and(Bool.and(offered,listed_current),Bool.and(live,Bool.not(called_off))) : Bool}

# A refusal says no turn is running exactly when the turn is not live, and
# never for a tool the turn merely withdrew or a turn the reader stopped.
law only_a_gone_turn_reads_as_no_turn:
  for +offered: Bool
  for +listed_current: Bool
  for +live: Bool
  for +called_off: Bool
  {no_turn(route(Seen{offered,listed_current,live,called_off})) ==
    Bool.not(live) : Bool}

# A refusal says the client has not listed this turn exactly when the turn is
# live and the generation this server listed is not the turn file's.
law only_a_live_turn_with_an_old_list_reads_as_earlier:
  for +offered: Bool
  for +listed_current: Bool
  for +live: Bool
  for +called_off: Bool
  {earlier(route(Seen{offered,listed_current,live,called_off})) ==
    Bool.and(live,Bool.not(listed_current)) : Bool}

law a_current_listed_running_call_is_accepted:
  {route(Seen{True{},True{},True{},False{}}) == Accepted{} : Verdict}

law a_stopped_turn_is_refused_as_called_off:
  {route(Seen{True{},True{},True{},True{}}) == CalledOff{} : Verdict}
