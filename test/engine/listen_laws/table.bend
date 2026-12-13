import Base
import ./LAWS.bend as L
import ./PROOF.bend as Proof

# Encode the reachable sets of live claims in the session's two-bit format.
def bits(state: L.ListenClaims) -> String:
  match state:
    case L.NoShortening{}: "0"
    case L.ShorteningSent{False{}}: "1"
    case L.ShorteningSent{True{}}: "3"

def transition(+prior: L.ListenClaims, +mode: L.Mode) -> String:
  Bool.pick(String, L.accepts(prior, mode), "+", "-") ++
  bits(L.commit(prior, mode)) ++ bits(L.cancel(L.decide_claim(prior, mode), prior, mode))

def row(+prior: L.ListenClaims) -> String:
  bits(prior) ++ " " ++ transition(prior, L.ShorteningOnly{}) ++ " " ++
  transition(prior, L.SettlingOnly{}) ++ " " ++ transition(prior, L.Either{})

def main() -> IO(Unit):
  IO.print(row(L.NoShortening{}) ++ "\n" ++ row(L.ShorteningSent{False{}}) ++ "\n" ++ row(L.ShorteningSent{True{}}))
