import Base

# One export position, seen from the peer that owns it. `held` counts the
# mentions the partner still holds. The owner mentions the export in a frame
# it sends. The partner calls it and releases mentions. Every position has
# this history, so a law here holds for every position. Position zero is the
# bootstrap object, which every partner may call, and is not one of these.
#
# A release here gives back one mention. The bounded arithmetic laws prove
# that a release of any size is admitted exactly when that many single
# releases are, and leaves the same count.
type Step is Data:
  Mention{}
  Release{}
  Call{}

def accepts(step: Step, +held: Nat) -> Bool:
  match step held:
    case Mention{} _: True{}
    case Release{} 0n: False{}
    case Call{} 0n: False{}
    case Release{} 1n+_: True{}
    case Call{} 1n+_: True{}

def after(step: Step, +held: Nat) -> Nat:
  match step held:
    case Mention{} 0n: 1n
    case Mention{} 1n+h: 2n+h
    case Release{} 0n: 0n
    case Release{} 1n+h: h
    case Call{} 0n: 0n
    case Call{} 1n+h: 1n+h

def run(+history: List<&2, Step>, +held: Nat) -> Nat:
  match history:
    case Nil{}: held
    case step <> rest: run(rest, after(step, held))

def admit(+ok: Bool, step: Step, tail: List<&2, Step>) -> List<&2, Step>:
  match ok:
    case True{}: step <> tail
    case False{}: tail

# The steps the session accepted, in order.
def accepted(+history: List<&2, Step>, +held: Nat) -> List<&2, Step>:
  match history:
    case Nil{}: Nil{}
    case step <> rest: admit(accepts(step, held), step, accepted(rest, after(step, held)))

def one_less(+count: Nat) -> Nat:
  match count:
    case 0n: 0n
    case 1n+rest: rest

# The count a list of steps accounts for, with no check of its own.
def account(+steps: List<&2, Step>, held: Nat) -> Nat:
  match steps:
    case Nil{}: held
    case step <> rest:
      match step:
        case Mention{}: account(rest, Nat.add(1n, held))
        case Release{}: account(rest, one_less(held))
        case Call{}: account(rest, held)

law the_table_equals_what_the_accepted_steps_account_for:
  for +history: List<&2, Step>
  for +held: Nat
  {run(history, held) == account(accepted(history, held), held) : Nat}

law a_refused_step_leaves_the_count:
  for +step: Step
  for +held: Nat
  {Bool.or(accepts(step, held), Nat.is_eq(after(step, held), held)) == True{} : Bool}

# What a partner can send without the owner: releases and calls.
def from_partner(+calls: List<&2, Bool>) -> List<&2, Step>:
  match calls:
    case Nil{}: Nil{}
    case call <> rest:
      match call:
        case True{}: Call{} <> from_partner(rest)
        case False{}: Release{} <> from_partner(rest)

law nothing_a_partner_sends_alone_is_accepted:
  for +calls: List<&2, Bool>
  {accepted(from_partner(calls), 0n) == Nil{} : List<&2, Step>}

def releases(+count: Nat) -> List<&2, Step>:
  match count:
    case 0n: Nil{}
    case 1n+rest: Release{} <> releases(rest)

# Once the partner gives back every mention it holds, a call is refused.
law a_fully_released_export_refuses_the_call:
  for +held: Nat
  {accepts(Call{}, run(releases(held), held)) == False{} : Bool}

law a_mention_makes_the_export_callable:
  for +held: Nat
  {accepts(Call{}, after(Mention{}, held)) == True{} : Bool}

# The import table is the same history seen from the other peer: the partner
# mentions its export, and this peer calls it and gives mentions back.

# One answer position. The partner asks a question there, sends calls to its
# answer, and retires it.
type Turn is Data:
  Ask{}
  Send{}
  Retire{}

def admits(turn: Turn, +live: Bool) -> Bool:
  match turn live:
    case Ask{} True{}: False{}
    case Ask{} False{}: True{}
    case Send{} True{}: True{}
    case Send{} False{}: False{}
    case Retire{} True{}: True{}
    case Retire{} False{}: False{}

def next(turn: Turn, +live: Bool) -> Bool:
  match turn live:
    case Ask{} True{}: True{}
    case Ask{} False{}: True{}
    case Send{} True{}: True{}
    case Send{} False{}: False{}
    case Retire{} True{}: False{}
    case Retire{} False{}: False{}

def answers(+history: List<&2, Turn>, +live: Bool) -> Bool:
  match history:
    case Nil{}: live
    case turn <> rest: answers(rest, next(turn, live))

def admit_turn(+ok: Bool, turn: Turn, tail: List<&2, Turn>) -> List<&2, Turn>:
  match ok:
    case True{}: turn <> tail
    case False{}: tail

def admitted(+history: List<&2, Turn>, +live: Bool) -> List<&2, Turn>:
  match history:
    case Nil{}: Nil{}
    case turn <> rest: admit_turn(admits(turn, live), turn, admitted(rest, next(turn, live)))

# The row a list of turns accounts for, with no check of its own.
def answer_account(+turns: List<&2, Turn>, live: Bool) -> Bool:
  match turns:
    case Nil{}: live
    case turn <> rest:
      match turn:
        case Ask{}: answer_account(rest, True{})
        case Send{}: answer_account(rest, live)
        case Retire{}: answer_account(rest, False{})

law the_answer_row_equals_what_the_admitted_turns_account_for:
  for +history: List<&2, Turn>
  for +live: Bool
  {answers(history, live) == answer_account(admitted(history, live), live) : Bool}

def unless_refused(+ok: Bool, changed: Bool, kept: Bool) -> Bool:
  match ok:
    case True{}: changed
    case False{}: kept

law a_refused_turn_leaves_the_row:
  for +turn: Turn
  for +live: Bool
  {next(turn, live) == unless_refused(admits(turn, live), next(turn, live), live) : Bool}

# What a partner can send without asking: calls to the answer and retirements.
def unasked(+sends: List<&2, Bool>) -> List<&2, Turn>:
  match sends:
    case Nil{}: Nil{}
    case send <> rest:
      match send:
        case True{}: Send{} <> unasked(rest)
        case False{}: Retire{} <> unasked(rest)

law nothing_reaches_an_answer_nobody_asked:
  for +sends: List<&2, Bool>
  {admitted(unasked(sends), False{}) == Nil{} : List<&2, Turn>}

law a_retired_answer_refuses_until_asked_again:
  for +history: List<&2, Turn>
  for +live: Bool
  {admits(Send{}, next(Retire{}, answers(history, live))) == False{} : Bool}
