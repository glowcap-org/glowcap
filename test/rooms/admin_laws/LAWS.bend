import Base

# The host alone classifies dismissed journal rows. Verified rows require
# reciprocal owner and bot evidence. An opening identifies one DM lifetime.
# Model output may supply one validated command for presentation. It cannot
# supply owner evidence, a delivery receipt, or a confirmation. Direct owner
# commands bypass this proposal ledger but invalidate outstanding offers.
type Command is Data:
  Command{action: Nat, name: Nat, role: Nat}

type Challenge is Data:
  Plain{}
  WithCode{code: Nat}
  CodeOnly{code: Nat}

type Proposal is Data:
  Proposal{command: Command, opening: Nat, barrier: Nat, challenge: Challenge}

# Yes stands for an accepted affirmative phrase. Bare confirm, malformed
# instructions and other verified requests are not affirmatives. The host
# supplies the remaining monotonic lifetime, saturated at zero. The barrier
# is the latest journal ID observed just after delivery. A higher reply ID
# establishes journal order. Reading the message is outside this model.
type Answer is Data:
  Yes{}
  Code{value: Nat}

type Reason is Data:
  Cancel{}
  OtherRequest{}
  Restart{}

type InboxRow is Data:
  Unverified{}
  Presented{delivered: Bool, proposal: Proposal}
  Reply{source: Nat, sent: Nat, left: Nat, answer: Answer}
  Invalidate{reason: Reason}

type Pending is Data:
  Waiting{proposal: Proposal}
  Empty{}

def matches(challenge: Challenge, answer: Answer) -> Bool:
  match challenge answer:
    case CodeOnly{_} Yes{}: False{}
    case CodeOnly{code} Code{given}: Nat.is_eq(code, given)
    case _ Yes{}: True{}
    case WithCode{code} Code{given}: Nat.is_eq(code, given)
    case Plain{} Code{_}: False{}

def later_than_offer(proposal: Proposal, sent: Nat) -> Bool:
  match proposal:
    case Proposal{_, _, barrier, _}: Nat.is_lt(barrier, sent)

def authorize(proposal: Proposal, source: Nat, left: Nat, answer: Answer) -> Bool:
  match proposal left:
    case _ 0n: False{}
    case Proposal{_, opening, _, challenge} 1n+_:
      Bool.and(Nat.is_eq(opening, source), matches(challenge, answer))

# A pre-existing affirmative or code cannot answer an unseen proposal.
# Any subsequent verified answer spends the slot, including a wrong code.
# Cancellation and intervening requests always revoke the previous slot.
def after_reply(later: Bool, proposal: Proposal) -> Pending:
  match later:
    case False{}: Waiting{proposal}
    case True{}: Empty{}

def remaining(event: InboxRow, state: Pending) -> Pending:
  match event state:
    case Unverified{} prior: prior
    case Presented{True{}, proposal} _: Waiting{proposal}
    case Reply{_, sent, _, _} Waiting{+proposal}: after_reply(later_than_offer(proposal, sent), proposal)
    case _ _: Empty{}

def release(approved: Bool, proposal: Proposal, tail: List<&2, Command>) -> List<&2, Command>:
  match approved proposal:
    case True{} Proposal{command, _, _, _}: command <> tail
    case False{} _: tail

def execute(event: InboxRow, state: Pending, later: List<&2, Command>) -> List<&2, Command>:
  match event state:
    case Reply{source, sent, left, answer} Waiting{+proposal}:
      release(Bool.and(later_than_offer(proposal, sent), authorize(proposal, source, left, answer)), proposal, later)
    case _ _: later

def run(history: List<&2, InboxRow>, +state: Pending) -> List<&2, Command>:
  match history:
    case Nil{}: Nil{}
    case +event <> rest: execute(event, state, run(rest, remaining(event, state)))

# Independent account by looking forward from each delivered proposal.
# Only the first verified follow-up can authorize it. No mutable slot is
# consulted and no subsequent proposal can change what was offered.
def consider(later: Bool, vote: Bool, rest: Bool) -> Bool:
  match later:
    case False{}: rest
    case True{}: vote

def consent(history: List<&2, InboxRow>, +proposal: Proposal) -> Bool:
  match history:
    case Unverified{} <> rest: consent(rest, proposal)
    case Reply{source, sent, left, answer} <> rest:
      consider(later_than_offer(proposal, sent), authorize(proposal, source, left, answer), consent(rest, proposal))
    case _: False{}

def credit(pending: Pending, history: List<&2, InboxRow>, later: List<&2, Command>) -> List<&2, Command>:
  match pending:
    case Empty{}: later
    case Waiting{+proposal}: release(consent(history, proposal), proposal, later)

def ledger(history: List<&2, InboxRow>) -> List<&2, Command>:
  match history:
    case Nil{}: Nil{}
    case Presented{True{}, proposal} <> +rest: credit(Waiting{proposal}, rest, ledger(rest))
    case _ <> rest: ledger(rest)

law each_delivery_contributes_only_its_next_authorized_command:
  for +history: List<&2, InboxRow>
  for +pending: Pending
  {run(history, pending) == credit(pending, history, ledger(history)) : List<&2, Command>}

# Fix the contents and multiplicity of each authorization independently.
law consent_releases_exactly_the_offered_command_or_nothing:
  for +action: Nat
  for +name: Nat
  for +role: Nat
  for +opening: Nat
  for +barrier: Nat
  for +challenge: Challenge
  for +tail: List<&2, Command>
  {[release(True{}, Proposal{Command{action,name,role},opening,barrier,challenge}, tail),
    release(False{}, Proposal{Command{action,name,role},opening,barrier,challenge}, tail)] ==
   [Command{action,name,role} <> tail, tail] : List<&2, List<&2, Command>>}

law expiry_wins_even_when_the_answer_is_correct:
  for +proposal: Proposal
  for +source: Nat
  for +answer: Answer
  {authorize(proposal, source, 0n, answer) == False{} : Bool}

law no_other_opening_can_approve:
  for +command: Command
  for +opening: Nat
  for +barrier: Nat
  for +challenge: Challenge
  for +source: Nat
  for +left: Nat
  for +answer: Answer
  for distinct: {Nat.is_eq(opening, source) == False{} : Bool}
  {authorize(Proposal{command,opening,barrier,challenge}, source, left, answer) == False{} : Bool}

law the_delivery_barrier_separates_queued_from_later_replies:
  for +command: Command
  for +opening: Nat
  for +rank: Nat
  for +gap: Nat
  for +challenge: Challenge
  {[later_than_offer(Proposal{command,opening,Nat.add(rank,gap),challenge}, rank),
    later_than_offer(Proposal{command,opening,rank,challenge}, Nat.add(rank,1n+gap))] ==
   [False{}, True{}] : List<&2, Bool>}

# Delivery supersedes any earlier slot. This covers a revised plan and
# a clarification that repeats the original command with a later barrier.
# The lifetime at reply time still comes from the original expiry.
# An owner affirmative spends the slot even for a code-only operation.
def accepts_yes(challenge: Challenge) -> Bool:
  match challenge:
    case CodeOnly{_}: False{}
    case _: True{}

law a_later_owner_yes_spends_the_proposal_but_never_releases_a_code_only_command:
  for prior: Pending
  for +command: Command
  for +opening: Nat
  for +barrier: Nat
  for +gap: Nat
  for +left: Nat
  for +challenge: Challenge
  for +rest: List<&2, InboxRow>
  {run(Presented{True{}, Proposal{command,opening,barrier,challenge}} <>
       Reply{opening,Nat.add(barrier,1n+gap),1n+left,Yes{}} <> rest, prior) ==
   release(accepts_yes(challenge), Proposal{command,opening,barrier,challenge}, run(rest, Empty{})) : List<&2, Command>}

law only_an_issued_matching_code_can_substitute_for_yes:
  for +command: Command
  for +opening: Nat
  for +barrier: Nat
  for +left: Nat
  for +issued: Nat
  for +given: Nat
  {[authorize(Proposal{command,opening,barrier,Plain{}}, opening, 1n+left, Code{given}),
    authorize(Proposal{command,opening,barrier,WithCode{issued}}, opening, 1n+left, Code{given}),
    authorize(Proposal{command,opening,barrier,CodeOnly{issued}}, opening, 1n+left, Code{given})] ==
   [False{}, Nat.is_eq(issued,given), Nat.is_eq(issued,given)] : List<&2, Bool>}

# Stop, remove and restart require two observations, one on entry and
# one immediately before down. These checks do not lock the remote bot.
# A missing container differs from a container with no readable report.
type Snapshot is Data:
  Absent{}
  Unreadable{}
  Report{running: Bool, open: Nat, sending: Nat, queued: Nat}

type Health is Data:
  Stopped{}
  Unavailable{}
  Idle{}
  Busy{}

def health(report: Snapshot) -> Health:
  match report:
    case Absent{}: Stopped{}
    case Unreadable{}: Unavailable{}
    case Report{False{},_,_,_}: Unavailable{}
    case Report{True{},0n,0n,0n}: Idle{}
    case Report{True{},_,_,_}: Busy{}

def permits(status: Health) -> Bool:
  match status:
    case Stopped{}: True{}
    case Idle{}: True{}
    case _: False{}

def take_down(first: Snapshot, last: Snapshot) -> Bool:
  Bool.and(permits(health(first)),permits(health(last)))

# Count evidence of work independently. The counters can overlap.
# Only zero matters, and mathematical addition cannot overflow.
def quiet(report: Snapshot) -> Bool:
  match report:
    case Absent{}: True{}
    case Report{True{},open,sending,queued}: Nat.is_eq(Nat.add(open,Nat.add(sending,queued)),0n)
    case _: False{}

law both_observations_must_establish_no_work:
  for +first: Snapshot
  for +last: Snapshot
  {take_down(first,last) == Bool.and(quiet(first),quiet(last)) : Bool}

# Deletion renames the bot's directory out of its name, removes the volumes
# that exist, then removes the directory. Present counts the volumes found
# at verification. Left counts those Docker still holds after a refusal.
# A resumed deletion starts from the renamed directory, so an earlier
# attempt may already have removed volumes. Docker's answer is an input.
type Finish is Data:
  Deleted{}
  Unchanged{}
  Incomplete{left: Nat}

def retire(resumed: Bool, +nothing_removed: Bool, +left: Nat) -> Finish:
  match resumed nothing_removed:
    case False{} True{}: Unchanged{}
    case _ _: Incomplete{left}

def settle(resumed: Bool, +present: Nat, +left: Nat) -> Finish:
  match left:
    case 0n: Deleted{}
    case 1n+_: retire(resumed, Nat.is_eq(present, left), left)

# A bot with no volume left is gone, however many were present and whether
# or not this attempt resumed an earlier one.
law deletion_ends_only_when_no_volume_remains:
  for +resumed: Bool
  for +present: Nat
  {settle(resumed, present, 0n) == Deleted{} : Finish}

# The name returns only when the first attempt removed nothing. A bot that
# held fewer than three volumes restores the same way.
law a_first_attempt_that_removed_nothing_restores_the_name:
  for +count: Nat
  {settle(False{}, 1n+count, 1n+count) == Unchanged{} : Finish}

# After any removal the name stays retired and the owner reads what remains.
law a_refusal_after_removal_reports_what_remains:
  for +left: Nat
  for +gap: Nat
  {settle(False{}, Nat.add(1n+left, 1n+gap), 1n+left) == Incomplete{1n+left} : Finish}

# A resumed deletion has no unchanged outcome. Restoring the name could
# revive a bot whose volumes an earlier attempt already removed.
law a_resumed_deletion_never_restores_the_name:
  for +present: Nat
  for +left: Nat
  {settle(True{}, present, 1n+left) == Incomplete{1n+left} : Finish}
