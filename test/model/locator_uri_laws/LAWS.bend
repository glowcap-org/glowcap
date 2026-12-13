import Base

# Locators, "URI Serialization" for peer locators. This models only the
# encoded authority, after the surrounding URI has been separated.
# An escape is one token even when it decodes to a dot. LiteralOther names
# an opaque non-dot byte. Byte validation and percent decoding stay in Zig.
type AuthorityData is Data:
  LiteralOther{byte: Nat}
  EscapedByte{byte: Nat}

type AuthorityToken is Data:
  DelimiterDot{}
  AuthorityByte{data: AuthorityData}

type Split is Data:
  MissingDot{}
  EmptyComponent{}
  Components{reversed_designator: List<&2, AuthorityToken>, transport: List<&2, AuthorityData>}

def finish(+designator: List<&2, AuthorityToken>, +transport: List<&2, AuthorityData>) -> Split:
  match designator transport:
    case Nil{} _: EmptyComponent{}
    case _ Nil{}: EmptyComponent{}
    case _ _: Components{designator, transport}

# Read right to left and prepend each transport byte. The first literal dot
# seen from this direction is the separator. The designator is left intact.
def split_encoded(+reversed: List<&2, AuthorityToken>, transport: List<&2, AuthorityData>) -> Split:
  match reversed:
    case Nil{}: MissingDot{}
    case DelimiterDot{} <> rest: finish(rest, transport)
    case AuthorityByte{data} <> rest: split_encoded(rest, data <> transport)

def reverse_into(+reversed: List<&2, AuthorityData>, suffix: List<&2, AuthorityData>) -> List<&2, AuthorityData>:
  match reversed:
    case Nil{}: suffix
    case data <> rest: reverse_into(rest, data <> suffix)

def with_suffix(+reversed_transport: List<&2, AuthorityData>, suffix: List<&2, AuthorityToken>) -> List<&2, AuthorityToken>:
  match reversed_transport:
    case Nil{}: suffix
    case data <> rest: AuthorityByte{data} <> with_suffix(rest, suffix)

law final_literal_dot_splits_the_encoded_authority:
  for +reversed_transport: List<&2, AuthorityData>
  for +reversed_designator: List<&2, AuthorityToken>
  for +transport_suffix: List<&2, AuthorityData>
  {split_encoded(with_suffix(reversed_transport, DelimiterDot{} <> reversed_designator), transport_suffix) ==
   finish(reversed_designator, reverse_into(reversed_transport, transport_suffix)) : Split}

law escaped_data_cannot_supply_the_missing_separator:
  for +reversed: List<&2, AuthorityData>
  for +transport_suffix: List<&2, AuthorityData>
  {split_encoded(with_suffix(reversed, Nil{}), transport_suffix) == MissingDot{} : Split}

law empty_designator_is_refused:
  for +transport: List<&2, AuthorityData>
  {finish(Nil{}, transport) == EmptyComponent{} : Split}

law empty_transport_is_refused:
  for +designator: List<&2, AuthorityToken>
  {finish(designator, Nil{}) == EmptyComponent{} : Split}

law nonempty_components_preserve_every_encoded_token:
  for +designator_head: AuthorityToken
  for +designator_tail: List<&2, AuthorityToken>
  for +transport_head: AuthorityData
  for +transport_tail: List<&2, AuthorityData>
  {finish(designator_head <> designator_tail, transport_head <> transport_tail) ==
   Components{designator_head <> designator_tail, transport_head <> transport_tail} : Split}
