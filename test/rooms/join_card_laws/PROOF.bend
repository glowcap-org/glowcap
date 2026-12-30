import Base
import ./LAWS.bend as L

law any_act_has_its_mark:
  for +act: L.Act
  for +slot: Nat
  {L.orange(L.mark(act, slot)) == L.says(act) : Bool}

def any_act_has_its_mark(act, slot):
  match act:
    case L.Connect{}: {==}
    case L.Join{}: {==}

def L.the_card_is_orange_exactly_when_it_says_connect(aim, session, reached, slot):
  any_act_has_its_mark(L.act(aim, session, reached), slot)

def L.a_connected_directory_is_joined_wherever_it_is(aim, reached): {==}

def L.another_directory_is_connected_first_whatever_the_server_does(session, reached, apart):
  Equal.cong(Bool, L.Act, up => L.named(Bool.or(up, False{})), L.connected(session), False{}, apart)

def L.this_servers_directory_needs_no_step_while_the_server_is_reached(session):
  match session:
    case L.Unheld{}: {==}
    case L.Connecting{}: {==}
    case L.Connected{}: {==}
    case L.Reconnecting{}: {==}
    case L.Disconnected{}: {==}

def L.this_servers_directory_is_like_any_other_while_the_server_is_away(session): {==}

def L.a_home_elsewhere_does_not_depend_on_this_server(session): {==}

def L.a_home_that_failed_is_connected_first(reached): {==}

def L.a_home_on_its_way_is_joined(reached): {==}
