import Base

# Where the card is aimed. `Own` is this server's directory, whether or not
# it is also home. `Home` is a home elsewhere.
type Aim is Data:
  Own{}
  Home{}
  Other{}

type Session is Data:
  Unheld{}
  Connecting{}
  Connected{}
  Reconnecting{}
  Disconnected{}

type Act is Data:
  Connect{}
  Join{}

# Colors are positions in the palette. Orange is the mark for a directory
# that is not connected and is none of them.
type Mark is Data:
  Orange{}
  Color{slot: Nat}

def connected(session: Session) -> Bool:
  match session:
    case Unheld{}: False{}
    case Connecting{}: False{}
    case Connected{}: True{}
    case Reconnecting{}: False{}
    case Disconnected{}: False{}

def failed(session: Session) -> Bool:
  match session:
    case Unheld{}: False{}
    case Connecting{}: False{}
    case Connected{}: False{}
    case Reconnecting{}: False{}
    case Disconnected{}: True{}

def straight(aim: Aim, session: Session, reached: Bool) -> Bool:
  match aim:
    case Own{}: reached
    case Home{}: Bool.not(failed(session))
    case Other{}: False{}

def named(straight: Bool) -> Act:
  match straight:
    case True{}: Join{}
    case False{}: Connect{}

def act(aim: Aim, +session: Session, reached: Bool) -> Act:
  named(Bool.or(connected(session), straight(aim, session, reached)))

def mark(act: Act, slot: Nat) -> Mark:
  match act:
    case Connect{}: Orange{}
    case Join{}: Color{slot}

def says(act: Act) -> Bool:
  match act:
    case Connect{}: True{}
    case Join{}: False{}

def orange(mark: Mark) -> Bool:
  match mark:
    case Orange{}: True{}
    case Color{_}: False{}

law the_card_is_orange_exactly_when_it_says_connect:
  for +aim: Aim
  for +session: Session
  for +reached: Bool
  for +slot: Nat
  {orange(mark(act(aim, session, reached), slot)) == says(act(aim, session, reached)) : Bool}

law a_connected_directory_is_joined_wherever_it_is:
  for +aim: Aim
  for +reached: Bool
  {act(aim, Connected{}, reached) == Join{} : Act}

law another_directory_is_connected_first_whatever_the_server_does:
  for +session: Session
  for +reached: Bool
  for apart: {connected(session) == False{} : Bool}
  {act(Other{}, session, reached) == Connect{} : Act}

law this_servers_directory_needs_no_step_while_the_server_is_reached:
  for +session: Session
  {act(Own{}, session, True{}) == Join{} : Act}

law this_servers_directory_is_like_any_other_while_the_server_is_away:
  for +session: Session
  {act(Own{}, session, False{}) == act(Other{}, session, False{}) : Act}

law a_home_elsewhere_does_not_depend_on_this_server:
  for +session: Session
  {act(Home{}, session, True{}) == act(Home{}, session, False{}) : Act}

law a_home_that_failed_is_connected_first:
  for +reached: Bool
  {act(Home{}, Disconnected{}, reached) == Connect{} : Act}

law a_home_on_its_way_is_joined:
  for +reached: Bool
  {[act(Home{}, Connecting{}, reached), act(Home{}, Reconnecting{}, reached)] ==
    [Join{}, Join{}] : List<&2, Act>}
