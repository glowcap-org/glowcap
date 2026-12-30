import Base
import ./LAWS.bend as L

def L.no_terms_show_every_row(of, what, who): {==}

law itself:
  for +a: Nat
  {Nat.is_eq(a, a) == True{} : Bool}

def itself(a):
  match a:
    case 0n: {==}
    case 1n+n: itself(n)

law or_true:
  for +x: Bool
  {Bool.or(x, True{}) == True{} : Bool}

def or_true(x):
  match x:
    case True{}: {==}
    case False{}: {==}

law and_false:
  for +x: Bool
  {Bool.and(x, False{}) == False{} : Bool}

def and_false(x):
  match x:
    case True{}: {==}
    case False{}: {==}

def join(before: List<&2, L.Term>, after: List<&2, L.Term>) -> List<&2, L.Term>:
  List.append(&2, L.Term, before, after)

type Facts is Data:
  Facts{choosy: Bool, keeps: Bool, drops: Bool}

def facts(+terms: List<&2, L.Term>, +of: Nat, +asks: Nat, +tag: Nat) -> Facts:
  Facts{L.choosy(terms, of, asks), L.keeps(terms, of, asks, tag), L.drops(terms, of, asks, tag)}

law another_list_is_not_asked:
  for +term: L.Term
  for +after: List<&2, L.Term>
  for +of: Nat
  for +asks: Nat
  for +tag: Nat
  for +apart: {Nat.is_eq(L.list_of(term), of) == False{} : Bool}
  {facts(term <> after, of, asks, tag) == facts(after, of, asks, tag) : Facts}

def another_list_is_not_asked(term, after, of, asks, tag, apart):
  match term:
    case L.Keep{+list, +question, +kept}:
      Equal.cong(Bool, Facts, same =>
        Facts{Bool.or(Bool.and(same, Nat.is_eq(question, asks)), L.choosy(after, of, asks)),
          Bool.or(Bool.and(Bool.and(same, Nat.is_eq(question, asks)), Nat.is_eq(kept, tag)), L.keeps(after, of, asks, tag)),
          L.drops(after, of, asks, tag)},
        Nat.is_eq(list, of), False{}, apart)
    case L.Drop{+list, +question, +dropped}:
      Equal.cong(Bool, Facts, same =>
        Facts{L.choosy(after, of, asks), L.keeps(after, of, asks, tag),
          Bool.or(Bool.and(Bool.and(same, Nat.is_eq(question, asks)), Nat.is_eq(dropped, tag)), L.drops(after, of, asks, tag))},
        Nat.is_eq(list, of), False{}, apart)

# One term in front changes the three facts the same way on both sides.
def behind(term: L.Term, facts: Facts, +of: Nat, +asks: Nat, +tag: Nat) -> Facts:
  match term facts:
    case L.Keep{+list, +question, kept} Facts{choosy, keeps, drops}:
      Facts{Bool.or(L.about(list, question, of, asks), choosy),
        Bool.or(Bool.and(L.about(list, question, of, asks), Nat.is_eq(kept, tag)), keeps), drops}
    case L.Drop{list, question, dropped} Facts{choosy, keeps, drops}:
      Facts{choosy, keeps, Bool.or(Bool.and(L.about(list, question, of, asks), Nat.is_eq(dropped, tag)), drops)}

law one_more_in_front:
  for +term: L.Term
  for +terms: List<&2, L.Term>
  for +of: Nat
  for +asks: Nat
  for +tag: Nat
  {facts(term <> terms, of, asks, tag) == behind(term, facts(terms, of, asks, tag), of, asks, tag) : Facts}

def one_more_in_front(term, terms, of, asks, tag):
  match term:
    case L.Keep{_, _, _}: {==}
    case L.Drop{_, _, _}: {==}

law anywhere_it_is_not_asked:
  for +before: List<&2, L.Term>
  for +term: L.Term
  for +after: List<&2, L.Term>
  for +of: Nat
  for +asks: Nat
  for +tag: Nat
  for +apart: {Nat.is_eq(L.list_of(term), of) == False{} : Bool}
  {facts(join(before, term <> after), of, asks, tag) == facts(join(before, after), of, asks, tag) : Facts}

def anywhere_it_is_not_asked(before, term, after, of, asks, tag, apart):
  match before:
    case Nil{}: another_list_is_not_asked(term, after, of, asks, tag, apart)
    case +first <> +more:
      +with = facts(join(more, term <> after), of, asks, tag)
      +without = facts(join(more, after), of, asks, tag)
      Equal.trans(Facts,
        facts(first <> join(more, term <> after), of, asks, tag),
        behind(first, with, of, asks, tag),
        facts(first <> join(more, after), of, asks, tag),
        one_more_in_front(first, join(more, term <> after), of, asks, tag),
        Equal.trans(Facts,
          behind(first, with, of, asks, tag), behind(first, without, of, asks, tag),
          facts(first <> join(more, after), of, asks, tag),
          Equal.cong(Facts, Facts, known => behind(first, known, of, asks, tag),
            with, without, anywhere_it_is_not_asked(more, term, after, of, asks, tag, apart)),
          Equal.sym(Facts,
            facts(first <> join(more, after), of, asks, tag), behind(first, without, of, asks, tag),
            one_more_in_front(first, join(more, after), of, asks, tag))))

def answered(facts: Facts) -> Bool:
  match facts:
    case Facts{choosy, keeps, drops}: L.answer(choosy, keeps, drops)

law the_same_rows_are_admitted:
  for +before: List<&2, L.Term>
  for +term: L.Term
  for +after: List<&2, L.Term>
  for +of: Nat
  for +asks: Nat
  for +tag: Nat
  for +apart: {Nat.is_eq(L.list_of(term), of) == False{} : Bool}
  {L.admits(join(before, term <> after), of, asks, tag) == L.admits(join(before, after), of, asks, tag) : Bool}

def the_same_rows_are_admitted(before, term, after, of, asks, tag, apart):
  Equal.cong(Facts, Bool, known => answered(known),
    facts(join(before, term <> after), of, asks, tag), facts(join(before, after), of, asks, tag),
    anywhere_it_is_not_asked(before, term, after, of, asks, tag, apart))

def L.a_term_for_another_list_changes_nothing(before, term, after, of, what, who, apart):
  +with = join(before, term <> after)
  +without = join(before, after)
  Equal.trans(Bool,
    Bool.and(L.admits(with, of, 0n, what), L.admits(with, of, 1n, who)),
    Bool.and(L.admits(without, of, 0n, what), L.admits(with, of, 1n, who)),
    Bool.and(L.admits(without, of, 0n, what), L.admits(without, of, 1n, who)),
    Equal.cong(Bool, Bool, x => Bool.and(x, L.admits(with, of, 1n, who)),
      L.admits(with, of, 0n, what), L.admits(without, of, 0n, what),
      the_same_rows_are_admitted(before, term, after, of, 0n, what, apart)),
    Equal.cong(Bool, Bool, x => Bool.and(L.admits(without, of, 0n, what), x),
      L.admits(with, of, 1n, who), L.admits(without, of, 1n, who),
      the_same_rows_are_admitted(before, term, after, of, 1n, who, apart)))

law it_is_dropped_here:
  for +after: List<&2, L.Term>
  for +of: Nat
  for +asks: Nat
  for +tag: Nat
  {L.drops(L.Drop{of, asks, tag} <> after, of, asks, tag) == True{} : Bool}

def it_is_dropped_here(after, of, asks, tag):
  +rest = L.drops(after, of, asks, tag)
  Equal.trans(Bool,
    Bool.or(Bool.and(Bool.and(Nat.is_eq(of, of), Nat.is_eq(asks, asks)), Nat.is_eq(tag, tag)), rest),
    Bool.or(Bool.and(Nat.is_eq(asks, asks), Nat.is_eq(tag, tag)), rest), True{},
    Equal.cong(Bool, Bool, x => Bool.or(Bool.and(Bool.and(x, Nat.is_eq(asks, asks)), Nat.is_eq(tag, tag)), rest),
      Nat.is_eq(of, of), True{}, itself(of)),
    Equal.trans(Bool,
      Bool.or(Bool.and(Nat.is_eq(asks, asks), Nat.is_eq(tag, tag)), rest),
      Bool.or(Nat.is_eq(tag, tag), rest), True{},
      Equal.cong(Bool, Bool, x => Bool.or(Bool.and(x, Nat.is_eq(tag, tag)), rest),
        Nat.is_eq(asks, asks), True{}, itself(asks)),
      Equal.cong(Bool, Bool, x => Bool.or(x, rest), Nat.is_eq(tag, tag), True{}, itself(tag))))

law it_is_dropped_anywhere:
  for +before: List<&2, L.Term>
  for +after: List<&2, L.Term>
  for +of: Nat
  for +asks: Nat
  for +tag: Nat
  {L.drops(join(before, L.Drop{of, asks, tag} <> after), of, asks, tag) == True{} : Bool}

def it_is_dropped_anywhere(before, after, of, asks, tag):
  match before:
    case Nil{}: it_is_dropped_here(after, of, asks, tag)
    case L.Keep{_, _, _} <> more: it_is_dropped_anywhere(more, after, of, asks, tag)
    case L.Drop{+list, +question, +dropped} <> +more:
      +here = Bool.and(L.about(list, question, of, asks), Nat.is_eq(dropped, tag))
      Equal.trans(Bool,
        Bool.or(here, L.drops(join(more, L.Drop{of, asks, tag} <> after), of, asks, tag)),
        Bool.or(here, True{}), True{},
        Equal.cong(Bool, Bool, x => Bool.or(here, x),
          L.drops(join(more, L.Drop{of, asks, tag} <> after), of, asks, tag), True{},
          it_is_dropped_anywhere(more, after, of, asks, tag)),
        or_true(here))

def L.an_answer_left_out_stays_out(before, after, of, asks, tag):
  +terms = join(before, L.Drop{of, asks, tag} <> after)
  +kept = Bool.or(Bool.not(L.choosy(terms, of, asks)), L.keeps(terms, of, asks, tag))
  Equal.trans(Bool,
    Bool.and(kept, Bool.not(L.drops(terms, of, asks, tag))), Bool.and(kept, False{}), False{},
    Equal.cong(Bool, Bool, x => Bool.and(kept, Bool.not(x)),
      L.drops(terms, of, asks, tag), True{}, it_is_dropped_anywhere(before, after, of, asks, tag)),
    and_false(kept))

law not_true_is_false:
  for +x: Bool
  for no: {Bool.not(x) == True{} : Bool}
  {x == False{} : Bool}

def not_true_is_false(x, no):
  match x:
    case True{}: Equal.sym(Bool, False{}, True{}, no)
    case False{}: {==}

def L.a_filter_that_spares_the_occupied_never_matches_one(terms, of, what, occupied, spares):
  +there = L.admits(terms, of, 1n, occupied)
  +fits = L.admits(terms, of, 0n, what)
  Equal.trans(Bool, Bool.and(fits, there), Bool.and(fits, False{}), False{},
    Equal.cong(Bool, Bool, x => Bool.and(fits, x), there, False{}, not_true_is_false(there, spares)),
    and_false(fits))
