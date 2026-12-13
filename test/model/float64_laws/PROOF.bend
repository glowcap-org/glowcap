import Base
import ./LAWS.bend as L

def L.all_binary64_nans_share_one_key(sign, payload_minus_one): {==}

def L.finite_values_keep_all_their_bits(sign, exponent, fraction): {==}

def L.infinities_keep_their_sign(sign): {==}

def L.opposite_signs_distinguish_every_zero_fraction_including_infinities(exponent):
  match exponent:
    case L.FiniteExponent{_}: {==}
    case L.AllOnesExponent{}: {==}

def L.nans_compare_equal_across_sign_and_payload(left_sign, right_sign, left_payload, right_payload): {==}

def L.finite_equality_compares_exact_fields(ls, le, lf, rs, re, rf): {==}

def L.nan_is_not_infinity(nan_sign, inf_sign, payload): {==}

law false_second:
  for +flag: Bool
  {Bool.and(flag, False{}) == False{} : Bool}

def false_second(flag):
  match flag:
    case False{}: {==}
    case True{}: {==}

def L.finite_and_nonfinite_are_distinct(fs, fe, ff, ns, nf):
  match nf:
    case 0n: false_second(L.same_sign(fs, ns))
    case 1n+_: {==}

law nat_equals_itself:
  for +value: Nat
  {Nat.is_eq(value, value) == True{} : Bool}

def nat_equals_itself(value):
  match value:
    case 0n: {==}
    case 1n+rest: nat_equals_itself(rest)

law same_sign_is_reflexive:
  for +sign: L.FloatSign
  {L.same_sign(sign, sign) == True{} : Bool}

def same_sign_is_reflexive(sign):
  match sign:
    case L.PositiveSign{}: {==}
    case L.NegativeSign{}: {==}

def L.each_bits_pattern_equals_itself(bits):
  match bits:
    case L.FloatBits{sign, L.AllOnesExponent{}, 0n}:
      %same_sign_is_reflexive(sign) : {Bool.and(L.same_sign(sign, sign), True{}) == Bool.and(_, True{}) : Bool}
      {==}
    case L.FloatBits{_, L.AllOnesExponent{}, 1n+_}: {==}
    case L.FloatBits{sign, L.FiniteExponent{exp}, frac}:
      f = Nat.is_eq(frac, frac)
      e = Nat.is_eq(exp, exp)
      s = L.same_sign(sign, sign)
      Equal.trans(Bool, Bool.and(s, Bool.and(e, f)), Bool.and(e, f), True{},
        Equal.cong(Bool, Bool, flag => Bool.and(flag, Bool.and(e, f)), s, True{}, same_sign_is_reflexive(sign)),
        Equal.trans(Bool, Bool.and(e, f), f, True{},
          Equal.cong(Bool, Bool, flag => Bool.and(flag, f), e, True{}, nat_equals_itself(exp)),
          nat_equals_itself(frac)))
