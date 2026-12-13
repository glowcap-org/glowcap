import Base

# Pinned CapTP draft, "op:listen", receiving rules for the next profile.
# One installed listener follows local promise aliases. Each definitive
# result may retire it, with at most one notification. IDs are opaque.
# Descriptor authorization, alias cycles, and publication have Zig witnesses.
type Mode is Data:
  ShorteningOnly{}
  SettlingOnly{}
  Either{}

type Terminal is Data:
  Fulfilled{value: Nat}
  Broken{cause: Nat}

type Resolution is Data:
  Settled{outcome: Terminal}
  Shortened{promise: Nat}

type Follow is Data:
  LocalAlias{promise: Nat}
  Resolved{result: Resolution}

type ListenState is Data:
  Subscribed{mode: Mode}
  Discarded{}
  Notified{result: Resolution}

type Listeners is Data:
  Listeners{first: ListenState, second: ListenState}

def wants(+mode: Mode, +result: Resolution) -> Bool:
  match mode result:
    case ShorteningOnly{} Shortened{_}: True{}
    case ShorteningOnly{} _: False{}
    case SettlingOnly{} Shortened{_}: False{}
    case _ _: True{}

def decide(+interested: Bool, result: Resolution) -> ListenState:
  match interested:
    case True{}: Notified{result}
    case False{}: Discarded{}

def observe(+listener: ListenState, follow: Follow) -> ListenState:
  match listener follow:
    case Subscribed{mode} Resolved{+result}: decide(wants(mode, result), result)
    case other _: other

def run(+history: List<&2, Follow>, listener: ListenState) -> ListenState:
  match history:
    case Nil{}: listener
    case event <> rest: run(rest, observe(listener, event))

law local_alias_waits:
  for +mode: Mode
  for +promise: Nat
  {observe(Subscribed{mode}, LocalAlias{promise}) == Subscribed{mode} : ListenState}

law shortening_discards_settling_only:
  for +promise: Nat
  {observe(Subscribed{SettlingOnly{}}, Resolved{Shortened{promise}}) == Discarded{} : ListenState}

law shortening_notifies_shortening_and_either:
  for +promise: Nat
  {Listeners{
    observe(Subscribed{ShorteningOnly{}}, Resolved{Shortened{promise}}),
    observe(Subscribed{Either{}}, Resolved{Shortened{promise}})
  } == Listeners{Notified{Shortened{promise}}, Notified{Shortened{promise}}} : Listeners}

law terminal_result_notifies_settling_and_either:
  for +outcome: Terminal
  {Listeners{
    observe(Subscribed{SettlingOnly{}}, Resolved{Settled{outcome}}),
    observe(Subscribed{Either{}}, Resolved{Settled{outcome}})
  } == Listeners{Notified{Settled{outcome}}, Notified{Settled{outcome}}} : Listeners}

law terminal_result_discards_shortening_only:
  for +outcome: Terminal
  {observe(Subscribed{ShorteningOnly{}}, Resolved{Settled{outcome}}) == Discarded{} : ListenState}

law finished_listeners_stay_finished:
  for +history: List<&2, Follow>
  for +result: Resolution
  {Listeners{run(history, Notified{result}), run(history, Discarded{})} ==
   Listeners{Notified{result}, Discarded{}} : Listeners}

# Sending rules for one live, admitted next-profile promise incarnation.
# Once shortening is sent, only the settling claim may end. Retirement
# disposes the entire row. Target validation and incarnation selection
# happen before this model's wire boundary.
type ListenClaims is Data:
  NoShortening{}
  ShorteningSent{settling_live: Bool}

type SendRequest is Data:
  RequestListen{mode: Mode}
  EndSettling{}

type ClaimDecision is Data:
  RefuseClaim{}
  TakeClaim{claims: ListenClaims}

def decide_claim(+claims: ListenClaims, +mode: Mode) -> ClaimDecision:
  match claims mode:
    case NoShortening{} ShorteningOnly{}: TakeClaim{ShorteningSent{False{}}}
    case NoShortening{} Either{}: TakeClaim{ShorteningSent{True{}}}
    case ShorteningSent{False{}} SettlingOnly{}: TakeClaim{ShorteningSent{True{}}}
    case _ _: RefuseClaim{}

def admitted(+decision: ClaimDecision) -> Bool:
  match decision:
    case RefuseClaim{}: False{}
    case TakeClaim{_}: True{}

def accepts(claims: ListenClaims, mode: Mode) -> Bool:
  admitted(decide_claim(claims, mode))

def apply_claim(+decision: ClaimDecision, claims: ListenClaims) -> ListenClaims:
  match decision:
    case RefuseClaim{}: claims
    case TakeClaim{updated}: updated

def commit(+claims: ListenClaims, mode: Mode) -> ListenClaims:
  apply_claim(decide_claim(claims, mode), claims)

def update(+claims: ListenClaims, +request: SendRequest) -> ListenClaims:
  match claims request:
    case ShorteningSent{_} EndSettling{}: ShorteningSent{False{}}
    case current RequestListen{mode}: commit(current, mode)
    case current _: current

def change_claims(+history: List<&2, SendRequest>, claims: ListenClaims) -> ListenClaims:
  match history:
    case Nil{}: claims
    case request <> rest: change_claims(rest, update(claims, request))

def has_shortening(+claims: ListenClaims) -> Bool:
  match claims:
    case NoShortening{}: False{}
    case ShorteningSent{_}: True{}

# The admissible next requests and the resulting claims depend only on
# what remains unclaimed. Express the transitions over the entire domain.
def admissible_modes(+state: ListenClaims) -> List<&2, Bool>:
  [accepts(state,ShorteningOnly{}),accepts(state,SettlingOnly{}),accepts(state,Either{})]

def available(state: ListenClaims) -> List<&2, Bool>:
  match state:
    case NoShortening{}: [True{},False{},True{}]
    case ShorteningSent{live}: [False{},Bool.not(live),False{}]

law admission_is_exactly_the_set_of_unclaimed_modes:
  for +state: ListenClaims
  {admissible_modes(state) == available(state) : List<&2, Bool>}

# Every admission consumes shortening permanently and leaves settlement
# available exactly for a shortening-only request. A refusal is a no-op.
def after_request(+allowed: Bool, current: ListenClaims, mode: Mode) -> ListenClaims:
  match allowed mode:
    case False{} _: current
    case True{} ShorteningOnly{}: ShorteningSent{False{}}
    case True{} _: ShorteningSent{True{}}

law later_requests_see_only_the_claims_taken_by_an_admitted_mode:
  for +state: ListenClaims
  for +mode: Mode
  for +later: List<&2, SendRequest>
  {change_claims(RequestListen{mode} <> later,state) ==
    change_claims(later,after_request(accepts(state,mode),state,mode)) : ListenClaims}

law releasing_settlement_never_rearms_shortening:
  for +live: Bool
  for +later: List<&2, SendRequest>
  {change_claims(EndSettling{} <> later,ShorteningSent{live}) ==
    change_claims(later,ShorteningSent{False{}}) : ListenClaims}

law sent_shortening_survives_all_later_requests:
  for +history: List<&2, SendRequest>
  for +settling: Bool
  {has_shortening(change_claims(history, ShorteningSent{settling})) == True{} : Bool}

# The most recent reservation is still queued. Only a successful
# reservation is retractable. An earlier sent claim stays live.
def retract(+state: ListenClaims, +mode: Mode) -> ListenClaims:
  match state mode:
    case ShorteningSent{_} SettlingOnly{}: ShorteningSent{False{}}
    case _ _: NoShortening{}

def cancel(+decision: ClaimDecision, prior: ListenClaims, mode: Mode) -> ListenClaims:
  match decision:
    case RefuseClaim{}: prior
    case TakeClaim{reserved}: retract(reserved, mode)

law cancelling_a_prepared_listen_is_invisible_to_every_continuation:
  for +prior: ListenClaims
  for +mode: Mode
  for +later: List<&2, SendRequest>
  {change_claims(later, cancel(decide_claim(prior, mode), prior, mode)) ==
   change_claims(later, prior) : ListenClaims}
