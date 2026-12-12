import Base
import ./LAWS.bend as L

def L.terminal_receipt_survives_every_history(history, original, candidate, ack, dispatched):
  match history:
    case Nil{}: {==}
    case L.CloseDirect{} <> rest:
      L.terminal_receipt_survives_every_history(rest, original, L.close(candidate), ack, dispatched)
    case L.LoseAck{} <> rest:
      L.terminal_receipt_survives_every_history(rest, original, candidate, False{}, dispatched)
    case L.Recover{authority} <> rest:
      match authority:
        case L.OriginalRoot{}:
          L.terminal_receipt_survives_every_history(rest, original, candidate, ack, dispatched)
        case L.WrongRoot{}:
          L.terminal_receipt_survives_every_history(rest, original, candidate, ack, dispatched)
        case L.WrongSource{}:
          L.terminal_receipt_survives_every_history(rest, original, candidate, ack, dispatched)
        case L.WrongIntent{}:
          L.terminal_receipt_survives_every_history(rest, original, candidate, ack, dispatched)

def L.committed_receipt_survives_every_history(history, original, candidate, ack, dispatched):
  L.terminal_receipt_survives_every_history(history, L.Committed{original}, candidate, ack, dispatched)

def L.terminal_unknown_survives_every_history(history, reason, candidate, ack, dispatched):
  L.terminal_receipt_survives_every_history(history, L.Unknown{reason}, candidate, ack, dispatched)

def L.terminal_refusal_survives_every_history(history, reason, candidate, ack, dispatched):
  L.terminal_receipt_survives_every_history(history, L.Refused{reason}, candidate, ack, dispatched)

def L.recovery_never_redispatches(history, original, candidate, ack, dispatched):
  match history:
    case Nil{}: {==}
    case L.CloseDirect{} <> rest:
      L.recovery_never_redispatches(rest, original, L.close(candidate), ack, dispatched)
    case L.LoseAck{} <> rest:
      L.recovery_never_redispatches(rest, original, candidate, False{}, dispatched)
    case L.Recover{authority} <> rest:
      L.recovery_never_redispatches(rest, L.recover(authority, original, candidate), candidate, ack, dispatched)

def L.unresolved_projection_preserves_payload(payload): {==}
def L.live_line_is_not_projected(payload): {==}
def L.absent_line_is_not_projected(payload): {==}
def L.unrelated_result_is_not_projected(opaque): {==}
def L.wrong_root_is_refused(original, candidate): {==}
def L.wrong_source_is_refused(original, candidate): {==}
def L.wrong_intent_is_refused(original, candidate): {==}
