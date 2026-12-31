import Base
import ./LARGEST.bend as L

law lift:
  for +larger: Bool
  for +a: Nat
  for +b: Nat
  for +x: Bool
  for +y: Bool
  {L.bytes(L.select(larger, L.Holding{1n+a, x}, L.Holding{1n+b, y})) ==
    1n+L.bytes(L.select(larger, L.Holding{a, x}, L.Holding{b, y})) : Nat}

def lift(larger, a, b, x, y):
  match larger:
    case True{}: {==}
    case False{}: {==}

def L.one_more_session_preserves_the_maximum(a, b, x, y):
  match a b:
    case 0n 0n: {==}
    case 0n 1n+_: {==}
    case 1n+_ 0n: {==}
    case 1n+i 1n+j:
      Equal.trans(Nat, L.bytes(L.select(Nat.is_lt(i, j), L.Holding{1n+i, x}, L.Holding{1n+j, y})),
        1n+L.bytes(L.consider(L.Holding{i, x}, L.Holding{j, y})), 1n+Nat.max(i, j),
        lift(Nat.is_lt(i, j), i, j, x, y),
        Equal.cong(Nat, Nat, n => 1n+n, L.bytes(L.consider(L.Holding{i, x}, L.Holding{j, y})), Nat.max(i, j),
          L.one_more_session_preserves_the_maximum(i, j, x, y)))

law no_greater_than_self:
  for +a: Nat
  {Nat.is_lt(a, a) == False{} : Bool}

def no_greater_than_self(a):
  match a:
    case 0n: {==}
    case 1n+i: no_greater_than_self(i)

def L.a_tie_keeps_the_first_session(a, x, y):
  %no_greater_than_self(a) : {L.select(Nat.is_lt(a, a), L.Holding{a, x}, L.Holding{a, y}) == L.select(_, L.Holding{a, x}, L.Holding{a, y}) : L.Candidate}
  {==}

def L.a_previous_ending_waits_for_release(winner): {==}

def L.only_a_live_winner_is_ended(amount, live): {==}
