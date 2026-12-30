import Base

# A term keeps or leaves out the rows of one list whose answer to one
# question is its tag. Lists, questions and tags are interned numbers.
type Term is Data:
  Keep{list: Nat, question: Nat, tag: Nat}
  Drop{list: Nat, question: Nat, tag: Nat}

def about(list: Nat, question: Nat, of: Nat, asks: Nat) -> Bool:
  Bool.and(Nat.is_eq(list, of), Nat.is_eq(question, asks))

# Whether any term keeps only some answers, whether one keeps this answer,
# and whether one leaves this answer out.
def choosy(terms: List<&2, Term>, +of: Nat, +asks: Nat) -> Bool:
  match terms:
    case Nil{}: False{}
    case Keep{list, question, _} <> rest: Bool.or(about(list, question, of, asks), choosy(rest, of, asks))
    case Drop{_, _, _} <> rest: choosy(rest, of, asks)

def keeps(terms: List<&2, Term>, +of: Nat, +asks: Nat, +tag: Nat) -> Bool:
  match terms:
    case Nil{}: False{}
    case Keep{list, question, kept} <> rest:
      Bool.or(Bool.and(about(list, question, of, asks), Nat.is_eq(kept, tag)), keeps(rest, of, asks, tag))
    case Drop{_, _, _} <> rest: keeps(rest, of, asks, tag)

def drops(terms: List<&2, Term>, +of: Nat, +asks: Nat, +tag: Nat) -> Bool:
  match terms:
    case Nil{}: False{}
    case Keep{_, _, _} <> rest: drops(rest, of, asks, tag)
    case Drop{list, question, dropped} <> rest:
      Bool.or(Bool.and(about(list, question, of, asks), Nat.is_eq(dropped, tag)), drops(rest, of, asks, tag))

def answer(choosy: Bool, keeps: Bool, drops: Bool) -> Bool:
  Bool.and(Bool.or(Bool.not(choosy), keeps), Bool.not(drops))

def admits(+terms: List<&2, Term>, +of: Nat, +asks: Nat, +tag: Nat) -> Bool:
  answer(choosy(terms, of, asks), keeps(terms, of, asks, tag), drops(terms, of, asks, tag))

# A row answers what it is and who is in it.
def kind() -> Nat: 0n
def occupancy() -> Nat: 1n

def shows(+terms: List<&2, Term>, +of: Nat, what: Nat, who: Nat) -> Bool:
  Bool.and(admits(terms, of, kind(), what), admits(terms, of, occupancy(), who))

def spares_the_occupied(terms: List<&2, Term>, of: Nat, occupied: Nat) -> Bool:
  Bool.not(admits(terms, of, occupancy(), occupied))

def list_of(term: Term) -> Nat:
  match term:
    case Keep{list, _, _}: list
    case Drop{list, _, _}: list

law no_terms_show_every_row:
  for +of: Nat
  for +what: Nat
  for +who: Nat
  {shows(Nil{}, of, what, who) == True{} : Bool}

law a_term_for_another_list_changes_nothing:
  for +before: List<&2, Term>
  for +term: Term
  for +after: List<&2, Term>
  for +of: Nat
  for +what: Nat
  for +who: Nat
  for +apart: {Nat.is_eq(list_of(term), of) == False{} : Bool}
  {shows(List.append(&2, Term, before, term <> after), of, what, who) ==
    shows(List.append(&2, Term, before, after), of, what, who) : Bool}

# No other term brings the row back, wherever it stands.
law an_answer_left_out_stays_out:
  for +before: List<&2, Term>
  for +after: List<&2, Term>
  for +of: Nat
  for +asks: Nat
  for +tag: Nat
  {admits(List.append(&2, Term, before, Drop{of, asks, tag} <> after), of, asks, tag) == False{} : Bool}

# The act on every match is told to spare a room somebody joins first, and
# such a filter matches no occupied room of any kind.
law a_filter_that_spares_the_occupied_never_matches_one:
  for +terms: List<&2, Term>
  for +of: Nat
  for +what: Nat
  for +occupied: Nat
  for spares: {spares_the_occupied(terms, of, occupied) == True{} : Bool}
  {shows(terms, of, what, occupied) == False{} : Bool}
