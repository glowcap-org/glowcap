import Base

# CapTP op:deliver-only and op:deliver. This is the next-profile receive
# plan after target, resolver, and mode admission. A result subscription
# requires an answer cell. A sender slot makes it wire-addressable.
# Preparation, allocation, recipient routing, and encoding are Zig witnesses.
type AnswerName is Data:
  WireAnswer{position: Nat}
  PrivateAnswer{serial: Nat}

type PipelineChoice is Data:
  NoPipeline{}
  AtWireAnswer{position: Nat}

type Delivery is Data:
  OneWay{}
  WithResult{pipeline: PipelineChoice, resolver: Nat}

type ResultPlan is Data:
  NoResultPlan{}
  ResultPlan{answer: AnswerName, resolver: Nat}

def plan(+delivery: Delivery, serial: Nat) -> ResultPlan:
  match delivery:
    case OneWay{}: NoResultPlan{}
    case WithResult{NoPipeline{}, resolver}: ResultPlan{PrivateAnswer{serial}, resolver}
    case WithResult{AtWireAnswer{position}, resolver}: ResultPlan{WireAnswer{position}, resolver}

def wire_targets(+result: ResultPlan, position: Nat) -> Bool:
  match result:
    case ResultPlan{WireAnswer{address}, _}: Nat.is_eq(address, position)
    case _: False{}

law deliver_only_owns_no_result_slot:
  for +serial: Nat
  {plan(OneWay{}, serial) == NoResultPlan{} : ResultPlan}

law resolver_only_keeps_its_callback_and_private_answer:
  for +serial: Nat
  for +resolver: Nat
  {plan(WithResult{NoPipeline{}, resolver}, serial) ==
   ResultPlan{PrivateAnswer{serial}, resolver} : ResultPlan}

law a_pipelined_result_uses_the_requested_wire_slot:
  for +serial: Nat
  for +position: Nat
  for +resolver: Nat
  {plan(WithResult{AtWireAnswer{position}, resolver}, serial) ==
   ResultPlan{WireAnswer{position}, resolver} : ResultPlan}

law wire_answer_descriptors_cannot_name_resolver_only_results:
  for +serial: Nat
  for +position: Nat
  for +resolver: Nat
  {wire_targets(plan(WithResult{NoPipeline{}, resolver}, serial), position) ==
   False{} : Bool}

law a_wire_answer_descriptor_addresses_only_its_position:
  for +serial: Nat
  for +position: Nat
  for +other: Nat
  for +resolver: Nat
  {wire_targets(plan(WithResult{AtWireAnswer{position}, resolver}, serial), other) ==
   Nat.is_eq(position, other) : Bool}
