import Base
import ./LAWS.bend as L

law within:
  for +mark: Nat
  for +extra: Nat
  {L.reaches(mark, Nat.add(mark, extra)) == True{} : Bool}

def within(mark, extra):
  match mark:
    case 0n: {==}
    case 1n+rest: within(rest, extra)

law a_share_written_leaves_the_rest:
  for +share: Nat
  for +more: Nat
  {more == L.left(share, Nat.add(share, more)) : Nat}

def a_share_written_leaves_the_rest(share, more):
  match share:
    case 0n: {==}
    case 1n+rest: a_share_written_leaves_the_rest(rest, more)

law less_than_a_share_leaves_nothing:
  for +free: Nat
  for +short: Nat
  {0n == L.left(Nat.add(free, 1n+short), free) : Nat}

def less_than_a_share_leaves_nothing(free, short):
  match free:
    case 0n: {==}
    case 1n+rest: less_than_a_share_leaves_nothing(rest, short)

def L.the_next_batch_finds_a_share_after_a_batch_that_wrote_one(share, more, freed_before, slack, given):
  %a_share_written_leaves_the_rest(share, more) : {L.reaches(share, Nat.add(_, freed_before)) == True{} : Bool}
  %given : {L.reaches(share, _) == True{} : Bool}
  within(share, slack)

def L.the_next_batch_finds_a_share_after_a_batch_that_wrote_every_free_page(free, short, slack):
  %less_than_a_share_leaves_nothing(free, short) : {L.reaches(Nat.add(free, 1n+short), Nat.add(_, Nat.add(Nat.add(free, 1n+short), 1n+Nat.add(short, slack)))) == True{} : Bool}
  within(Nat.add(free, 1n+short), 1n+Nat.add(short, slack))

def L.the_pages_free_or_about_to_be_never_fall(share, more, freed_before, extra):
  %a_share_written_leaves_the_rest(share, more) : {L.reaches(Nat.add(Nat.add(more, freed_before), share), Nat.add(Nat.add(Nat.add(_, freed_before), share), extra)) == True{} : Bool}
  within(Nat.add(Nat.add(more, freed_before), share), extra)

def L.the_pages_held_back_start_as_two_shares(share, rest):
  within(Nat.add(share, share), rest)

def L.a_delete_never_spends_pages_the_collector_still_holds(borrowed, room, proposed):
  match borrowed:
    case 1n+b: L.a_delete_never_spends_pages_the_collector_still_holds(b, room, proposed)
    case 0n:
      match room proposed:
        case 0n _: {==}
        case 1n+r 0n: {==}
        case 1n+r 1n+p: L.a_delete_never_spends_pages_the_collector_still_holds(0n, r, p)

def L.a_delete_can_use_its_whole_share_when_it_fits(borrowed, proposed, extra):
  match borrowed:
    case 1n+b: L.a_delete_can_use_its_whole_share_when_it_fits(b, proposed, extra)
    case 0n:
      match proposed:
        case 0n:
          match extra:
            case 0n: {==}
            case 1n+_: {==}
        case 1n+p:
          %L.a_delete_can_use_its_whole_share_when_it_fits(0n, p, extra) : {1n+Nat.min(Nat.add(p, extra), p) == 1n+_ : Nat}
          {==}

def L.reported_refusal_agrees_with_admission_during_collection(borrowed, soft, kept):
  match borrowed:
    case 0n: {==}
    case 1n+rest: L.reported_refusal_agrees_with_admission_during_collection(rest, soft, kept)
