import Base
import ./LAWS.bend as L

def L.slots_project_their_minted_wire_roles(position): {==}

def L.broken_slots_have_no_reference(mint, position):
  match mint:
    case L.Local{}: {==}
    case L.Remote{}: {==}

def L.settlement_preserves_mint_and_position(mint, position, outcome):
  match outcome:
    case L.Fulfill{}: {==}
    case L.Break{}: {==}

def L.settlement_refuses_a_second_transition(mint, position, first, second):
  match first:
    case L.Fulfill{}: {==}
    case L.Break{}: {==}
