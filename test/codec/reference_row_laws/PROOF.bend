import Base
import ./LAWS.bend as L

def L.a_sent_reference_arrives_as_the_same_row_seen_from_the_other_side(codec, ref):
  match codec ref:
    case L.Syrup{} L.Near{pos, shape}:
      match shape:
        case L.Object{}: {==}
        case L.Promise{}: {==}
    case L.Syrup{} L.Far{pos, shape}: {==}
    case L.Syrup{} L.Answer{pos}: {==}
    case L.Capnp{} L.Near{pos, shape}: {==}
    case L.Capnp{} L.Far{pos, shape}: {==}
    case L.Capnp{} L.Answer{pos}: {==}

def L.both_codecs_name_one_row(ref):
  match ref:
    case L.Near{pos, shape}:
      match shape:
        case L.Object{}: {==}
        case L.Promise{}: {==}
    case L.Far{pos, shape}: {==}
    case L.Answer{pos}: {==}

def L.sending_it_back_under_either_codec_returns_the_row(first, second, ref):
  match first second ref:
    case L.Syrup{} L.Syrup{} L.Near{pos, shape}:
      match shape:
        case L.Object{}: {==}
        case L.Promise{}: {==}
    case L.Syrup{} L.Capnp{} L.Near{pos, shape}:
      match shape:
        case L.Object{}: {==}
        case L.Promise{}: {==}
    case L.Syrup{} L.Syrup{} L.Far{pos, shape}: {==}
    case L.Syrup{} L.Capnp{} L.Far{pos, shape}: {==}
    case L.Syrup{} L.Syrup{} L.Answer{pos}: {==}
    case L.Syrup{} L.Capnp{} L.Answer{pos}: {==}
    case L.Capnp{} L.Syrup{} L.Near{pos, shape}: {==}
    case L.Capnp{} L.Capnp{} L.Near{pos, shape}: {==}
    case L.Capnp{} L.Syrup{} L.Far{pos, shape}:
      match shape:
        case L.Object{}: {==}
        case L.Promise{}: {==}
    case L.Capnp{} L.Capnp{} L.Far{pos, shape}: {==}
    case L.Capnp{} L.Syrup{} L.Answer{pos}: {==}
    case L.Capnp{} L.Capnp{} L.Answer{pos}: {==}

def L.an_offered_export_keeps_its_shape(codec, pos, shape):
  match codec shape:
    case L.Syrup{} L.Object{}: {==}
    case L.Syrup{} L.Promise{}: {==}
    case L.Capnp{} _: {==}
