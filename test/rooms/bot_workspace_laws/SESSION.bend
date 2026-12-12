import Base

# Route identities include the audience, grant and opening. Invocation
# tokens are fresh for each run, including retries after a restart. This
# models routing local effects and Rooms views. A provider retains its own
# context across turns, including what it was shown in different routes.
type Mode is Data:
  Conversation{}
  Bot{}

type Key is Data:
  ByRoute{route: Nat}
  ByBot{}

type Agent is Data:
  Idle{provider: Nat}
  Active{provider: Nat, route: Nat, token: Nat}

def key(mode: Mode, route: Nat) -> Key:
  match mode:
    case Conversation{}: ByRoute{route}
    case Bot{}: ByBot{}

def provider(agent: Agent) -> Nat:
  match agent:
    case Idle{id}: id
    case Active{id, _, _}: id

def admit(agent: Agent, route: Nat, token: Nat) -> Agent:
  match agent:
    case Idle{id}: Active{id, route, token}
    case Active{id, held, owner}: Active{id, held, owner}

def restart(agent: Agent) -> Agent:
  Idle{provider(agent)}

def publishes(agent: Agent, token: Nat, route: Nat) -> Bool:
  match agent:
    case Idle{_}: False{}
    case Active{_, audience, owner}: Bool.and(Nat.is_eq(token, owner), Nat.is_eq(route, audience))

law bot_session_identity_is_independent_of_its_route:
  for +from: Nat
  for +to: Nat
  {key(Bot{}, from) == key(Bot{}, to) : Key}

law conversation_scope_uses_its_own_route_key:
  for +route: Nat
  {key(Conversation{}, route) == ByRoute{route} : Key}

law enabling_sharing_uses_a_separate_key:
  for +route: Nat
  {key(Bot{}, route) == ByBot{} : Key}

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

law a_current_turn_can_publish_to_its_own_view:
  for +id: Nat
  for +held: Nat
  for +owner: Nat
  {publishes(Active{id, held, owner}, owner, held) == True{} : Bool}
