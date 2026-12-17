import Base
import ./LAWS.bend as L

def L.the_table_equals_what_the_accepted_steps_account_for(history, held):
  match history:
    case Nil{}: {==}
    case step <> rest:
      match step held:
        case L.Mention{} 0n: L.the_table_equals_what_the_accepted_steps_account_for(rest, 1n)
        case L.Mention{} 1n+h: L.the_table_equals_what_the_accepted_steps_account_for(rest, 2n+h)
        case L.Release{} 0n: L.the_table_equals_what_the_accepted_steps_account_for(rest, 0n)
        case L.Release{} 1n+h: L.the_table_equals_what_the_accepted_steps_account_for(rest, h)
        case L.Call{} 0n: L.the_table_equals_what_the_accepted_steps_account_for(rest, 0n)
        case L.Call{} 1n+h: L.the_table_equals_what_the_accepted_steps_account_for(rest, 1n+h)

def L.a_refused_step_leaves_the_count(step, held):
  match step held:
    case L.Mention{} 0n: {==}
    case L.Mention{} 1n+h: {==}
    case L.Release{} 0n: {==}
    case L.Release{} 1n+h: {==}
    case L.Call{} 0n: {==}
    case L.Call{} 1n+h: {==}

def L.nothing_a_partner_sends_alone_is_accepted(calls):
  match calls:
    case Nil{}: {==}
    case call <> rest:
      match call:
        case True{}: L.nothing_a_partner_sends_alone_is_accepted(rest)
        case False{}: L.nothing_a_partner_sends_alone_is_accepted(rest)

def L.a_fully_released_export_refuses_the_call(held):
  match held:
    case 0n: {==}
    case 1n+h: L.a_fully_released_export_refuses_the_call(h)

def L.a_mention_makes_the_export_callable(held):
  match held:
    case 0n: {==}
    case 1n+h: {==}

def L.the_answer_row_equals_what_the_admitted_turns_account_for(history, live):
  match history:
    case Nil{}: {==}
    case turn <> rest:
      match turn live:
        case L.Ask{} True{}: L.the_answer_row_equals_what_the_admitted_turns_account_for(rest, True{})
        case L.Ask{} False{}: L.the_answer_row_equals_what_the_admitted_turns_account_for(rest, True{})
        case L.Send{} True{}: L.the_answer_row_equals_what_the_admitted_turns_account_for(rest, True{})
        case L.Send{} False{}: L.the_answer_row_equals_what_the_admitted_turns_account_for(rest, False{})
        case L.Retire{} True{}: L.the_answer_row_equals_what_the_admitted_turns_account_for(rest, False{})
        case L.Retire{} False{}: L.the_answer_row_equals_what_the_admitted_turns_account_for(rest, False{})

def L.a_refused_turn_leaves_the_row(turn, live):
  match turn live:
    case L.Ask{} True{}: {==}
    case L.Ask{} False{}: {==}
    case L.Send{} True{}: {==}
    case L.Send{} False{}: {==}
    case L.Retire{} True{}: {==}
    case L.Retire{} False{}: {==}

def L.nothing_reaches_an_answer_nobody_asked(sends):
  match sends:
    case Nil{}: {==}
    case send <> rest:
      match send:
        case True{}: L.nothing_reaches_an_answer_nobody_asked(rest)
        case False{}: L.nothing_reaches_an_answer_nobody_asked(rest)

def retired(+live: Bool) -> {L.admits(L.Send{}, L.next(L.Retire{}, live)) == False{} : Bool}:
  match live:
    case True{}: {==}
    case False{}: {==}

def L.a_retired_answer_refuses_until_asked_again(history, live):
  retired(L.answers(history, live))
