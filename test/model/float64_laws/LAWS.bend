import Base

# Model.md "Float64" and "Pass Invariant Equality". Use the IEEE binary64
# fields after bit extraction. The Nat in FiniteExponent represents a field
# below the all-ones 11-bit exponent. Fractions represent 52-bit fields.
# The laws need no arithmetic on floats or assumptions about NaN payloads.
# Bit extraction, actual hashing, and wire round trips are Zig witnesses.
type FloatSign is Data:
  PositiveSign{}
  NegativeSign{}

type ExponentField is Data:
  FiniteExponent{bits: Nat}
  AllOnesExponent{}

type FloatBits is Data:
  FloatBits{sign: FloatSign, exponent: ExponentField, fraction: Nat}

type FloatKey is Data:
  NaNKey{}
  ExactBits{bits: FloatBits}

def key(+bits: FloatBits) -> FloatKey:
  match bits:
    case FloatBits{_, AllOnesExponent{}, 1n+_}: NaNKey{}
    case other: ExactBits{other}

def same_sign(+left: FloatSign, +right: FloatSign) -> Bool:
  match left right:
    case PositiveSign{} PositiveSign{}: True{}
    case NegativeSign{} NegativeSign{}: True{}
    case _ _: False{}

def same_exponent(+left: ExponentField, +right: ExponentField) -> Bool:
  match left right:
    case FiniteExponent{a} FiniteExponent{b}: Nat.is_eq(a, b)
    case AllOnesExponent{} AllOnesExponent{}: True{}
    case _ _: False{}

def same_bits(+left: FloatBits, +right: FloatBits) -> Bool:
  match left right:
    case FloatBits{ls, le, lf} FloatBits{rs, re, rf}:
      Bool.and(same_sign(ls, rs), Bool.and(same_exponent(le, re), Nat.is_eq(lf, rf)))

def equal_keys(+left: FloatKey, +right: FloatKey) -> Bool:
  match left right:
    case NaNKey{} NaNKey{}: True{}
    case ExactBits{a} ExactBits{b}: same_bits(a, b)
    case _ _: False{}

def equal(left: FloatBits, right: FloatBits) -> Bool:
  equal_keys(key(left), key(right))

law all_binary64_nans_share_one_key:
  for +sign: FloatSign
  for +payload_minus_one: Nat
  {key(FloatBits{sign, AllOnesExponent{}, 1n+payload_minus_one}) == NaNKey{} : FloatKey}

law finite_values_keep_all_their_bits:
  for +sign: FloatSign
  for +exponent: Nat
  for +fraction: Nat
  {key(FloatBits{sign, FiniteExponent{exponent}, fraction}) ==
   ExactBits{FloatBits{sign, FiniteExponent{exponent}, fraction}} : FloatKey}

law infinities_keep_their_sign:
  for +sign: FloatSign
  {key(FloatBits{sign, AllOnesExponent{}, 0n}) ==
   ExactBits{FloatBits{sign, AllOnesExponent{}, 0n}} : FloatKey}

law opposite_signs_distinguish_every_zero_fraction_including_infinities:
  for +exponent: ExponentField
  {equal(FloatBits{PositiveSign{},exponent,0n}, FloatBits{NegativeSign{},exponent,0n}) == False{} : Bool}

law nans_compare_equal_across_sign_and_payload:
  for +left_sign: FloatSign
  for +right_sign: FloatSign
  for +left_payload: Nat
  for +right_payload: Nat
  {equal(FloatBits{left_sign, AllOnesExponent{}, 1n+left_payload},
         FloatBits{right_sign, AllOnesExponent{}, 1n+right_payload}) == True{} : Bool}

law finite_equality_compares_exact_fields:
  for +ls: FloatSign
  for +le: Nat
  for +lf: Nat
  for +rs: FloatSign
  for +re: Nat
  for +rf: Nat
  {equal(FloatBits{ls, FiniteExponent{le}, lf}, FloatBits{rs, FiniteExponent{re}, rf}) ==
   Bool.and(same_sign(ls, rs), Bool.and(Nat.is_eq(le, re), Nat.is_eq(lf, rf))) : Bool}

law nan_is_not_infinity:
  for +nan_sign: FloatSign
  for +inf_sign: FloatSign
  for +payload: Nat
  {equal(FloatBits{nan_sign, AllOnesExponent{}, 1n+payload},
         FloatBits{inf_sign, AllOnesExponent{}, 0n}) == False{} : Bool}

law finite_and_nonfinite_are_distinct:
  for +finite_sign: FloatSign
  for +finite_exponent: Nat
  for +finite_fraction: Nat
  for +nonfinite_sign: FloatSign
  for +nonfinite_fraction: Nat
  {equal(FloatBits{finite_sign, FiniteExponent{finite_exponent}, finite_fraction},
         FloatBits{nonfinite_sign, AllOnesExponent{}, nonfinite_fraction}) == False{} : Bool}

law each_bits_pattern_equals_itself:
  for +bits: FloatBits
  {equal(bits, bits) == True{} : Bool}
