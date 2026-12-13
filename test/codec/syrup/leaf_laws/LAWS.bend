import Base

# Notation, "String", "Symbol", and "ByteArray". Start after the decimal
# width and marker have been read. Naturals stand for opaque bytes.
# Decimal validation, UTF-8 checks, and byte layout have Zig witnesses.
type LeafKind is Data:
  StringLeaf{}
  SymbolLeaf{}
  BinaryLeaf{}

type LeafRead is Data:
  TruncatedLeaf{}
  LeafBody{kind: LeafKind, payload: List<&2, Nat>, suffix: List<&2, Nat>}

def width(+bytes: List<&2, Nat>) -> Nat:
  match bytes:
    case Nil{}: 0n
    case _ <> rest: 1n+width(rest)

def prepend(+body: LeafRead, byte: Nat) -> LeafRead:
  match body:
    case TruncatedLeaf{}: TruncatedLeaf{}
    case LeafBody{kind, payload, suffix}: LeafBody{kind, byte <> payload, suffix}

def read_body(+wanted: Nat, +bytes: List<&2, Nat>, kind: LeafKind) -> LeafRead:
  match wanted bytes:
    case 0n _: LeafBody{kind, Nil{}, bytes}
    case 1n+_ Nil{}: TruncatedLeaf{}
    case 1n+n byte <> rest: prepend(read_body(n, rest, kind), byte)

law counted_body_leaves_the_exact_suffix:
  for +kind: LeafKind
  for +payload: List<&2, Nat>
  for +suffix: List<&2, Nat>
  {read_body(width(payload), List.append(&2, Nat, payload, suffix), kind) ==
   LeafBody{kind, payload, suffix} : LeafRead}

law insufficient_bytes_are_refused:
  for +kind: LeafKind
  for +bytes: List<&2, Nat>
  for +missing_minus_one: Nat
  {read_body(Nat.add(width(bytes), 1n+missing_minus_one), bytes, kind) == TruncatedLeaf{} : LeafRead}
