import Base
import ./LAWS.bend as L

def L.final_literal_dot_splits_the_encoded_authority(reversed_transport, reversed_designator, transport_suffix):
  match reversed_transport:
    case Nil{}: {==}
    case data <> rest: L.final_literal_dot_splits_the_encoded_authority(rest, reversed_designator, data <> transport_suffix)

def L.escaped_data_cannot_supply_the_missing_separator(reversed, transport_suffix):
  match reversed:
    case Nil{}: {==}
    case data <> rest: L.escaped_data_cannot_supply_the_missing_separator(rest, data <> transport_suffix)

def L.empty_designator_is_refused(transport):
  match transport:
    case Nil{}: {==}
    case _ <> _: {==}

def L.empty_transport_is_refused(designator):
  match designator:
    case Nil{}: {==}
    case _ <> _: {==}

def L.nonempty_components_preserve_every_encoded_token(designator_head, designator_tail, transport_head, transport_tail): {==}
