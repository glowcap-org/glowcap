import Base

# A reference that names a session row is a table and a position. The sender
# writes it from its own side, and the receiver reads it from the other side.
# Sturdy, routed, and broken references name no session row and are not here.
type Shape is Data:
  Object{}
  Promise{}

type Ref is Data:
  Near{pos: Nat, shape: Shape}
  Far{pos: Nat, shape: Shape}
  Answer{pos: Nat}

type Codec is Data:
  Syrup{}
  Capnp{}

# The row is stated without either codec: the holder's table and the position.
type Row is Data:
  ExportRow{pos: Nat}
  ImportRow{pos: Nat}
  AnswerRow{pos: Nat}

def row(ref: Ref) -> Row:
  match ref:
    case Near{pos, shape}: ExportRow{pos}
    case Far{pos, shape}: ImportRow{pos}
    case Answer{pos}: AnswerRow{pos}

# One peer's export is the other peer's import, at the same position.
def across(seen: Row) -> Row:
  match seen:
    case ExportRow{pos}: ImportRow{pos}
    case ImportRow{pos}: ExportRow{pos}
    case AnswerRow{pos}: AnswerRow{pos}

# Syrup writes four records. `desc:export` says nothing of object or promise.
type SyrupWire is Data:
  DescExport{pos: Nat}
  DescImportObject{pos: Nat}
  DescImportPromise{pos: Nat}
  DescAnswer{pos: Nat}

def syrup_encode(ref: Ref) -> SyrupWire:
  match ref:
    case Near{pos, shape}:
      match shape:
        case Object{}: DescImportObject{pos}
        case Promise{}: DescImportPromise{pos}
    case Far{pos, shape}: DescExport{pos}
    case Answer{pos}: DescAnswer{pos}

def syrup_decode(wire: SyrupWire) -> Ref:
  match wire:
    case DescExport{pos}: Near{pos, Object{}}
    case DescImportObject{pos}: Far{pos, Object{}}
    case DescImportPromise{pos}: Far{pos, Promise{}}
    case DescAnswer{pos}: Answer{pos}

# Cap'n Proto writes the sender's own arm with an object or promise flag, and the reader
# swaps the arm.
type CapnpWire is Data:
  TagNear{pos: Nat, shape: Shape}
  TagFar{pos: Nat, shape: Shape}
  TagPromise{pos: Nat}

def capnp_encode(ref: Ref) -> CapnpWire:
  match ref:
    case Near{pos, shape}: TagNear{pos, shape}
    case Far{pos, shape}: TagFar{pos, shape}
    case Answer{pos}: TagPromise{pos}

def capnp_decode(wire: CapnpWire) -> Ref:
  match wire:
    case TagNear{pos, shape}: Far{pos, shape}
    case TagFar{pos, shape}: Near{pos, shape}
    case TagPromise{pos}: Answer{pos}

# What the receiver holds after the sender writes `ref` under `codec`.
def carry(codec: Codec, ref: Ref) -> Ref:
  match codec:
    case Syrup{}: syrup_decode(syrup_encode(ref))
    case Capnp{}: capnp_decode(capnp_encode(ref))

law a_sent_reference_arrives_as_the_same_row_seen_from_the_other_side:
  for +codec: Codec
  for +ref: Ref
  {row(carry(codec, ref)) == across(row(ref)) : Row}

law both_codecs_name_one_row:
  for +ref: Ref
  {row(carry(Syrup{}, ref)) == row(carry(Capnp{}, ref)) : Row}

# A peer that reads under one codec and writes under the other hands back the
# row it was sent.
law sending_it_back_under_either_codec_returns_the_row:
  for +first: Codec
  for +second: Codec
  for +ref: Ref
  {row(carry(second, carry(first, ref))) == row(ref) : Row}

def offered_shape(ref: Ref) -> Shape:
  match ref:
    case Near{pos, shape}: shape
    case Far{pos, shape}: shape
    case Answer{pos}: Promise{}

# Whether an offered export is an object or a promise reaches the importer
# under both codecs.
law an_offered_export_keeps_its_shape:
  for +codec: Codec
  for +pos: Nat
  for +shape: Shape
  {offered_shape(carry(codec, Near{pos, shape})) == shape : Shape}
