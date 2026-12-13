import Base
import ./LAWS.bend as L

def L.arbitrary_unrelated_releases_leave_the_observed_position_unchanged(others,later,row):
  match others:
    case Nil{}: {==}
    case _ <> rest: L.arbitrary_unrelated_releases_leave_the_observed_position_unchanged(rest,later,row)

def L.exactly_one_release_makes_a_live_slot_reusable(before,after,stamp):
  +tail = L.unrelated(after,Nil{})
  Equal.trans(L.Attempt,
    L.prepare(L.unrelated(before,L.Own{} <> tail),L.Pipelined{stamp}),
    L.prepare(tail,L.Absent{}), L.PreparedBatch{L.Absent{}},
    L.arbitrary_unrelated_releases_leave_the_observed_position_unchanged(before,L.Own{} <> tail,L.Pipelined{stamp}),
    L.arbitrary_unrelated_releases_leave_the_observed_position_unchanged(after,Nil{},L.Absent{}))

def L.a_second_release_regardless_of_distance_refuses_the_entire_batch(before,between,after,row):
  match row:
    case L.Absent{}:
      L.arbitrary_unrelated_releases_leave_the_observed_position_unchanged(before,L.Own{} <> L.unrelated(between,L.Own{} <> after),L.Absent{})
    case L.Pipelined{stamp}:
      +tail = L.unrelated(between,L.Own{} <> after)
      Equal.trans(L.Attempt,
        L.prepare(L.unrelated(before,L.Own{} <> tail),L.Pipelined{stamp}),L.prepare(tail,L.Absent{}),L.Refused{},
        L.arbitrary_unrelated_releases_leave_the_observed_position_unchanged(before,L.Own{} <> tail,L.Pipelined{stamp}),
        L.arbitrary_unrelated_releases_leave_the_observed_position_unchanged(between,L.Own{} <> after,L.Absent{}))

law poison:
  for +before: List<&2, L.Item>
  for +after: List<&2, L.Item>
  for +row: L.Row
  {L.prepare(List.append(&2,L.Item,before,L.Invalid{} <> after),row) == L.Refused{} : L.Attempt}

def poison(before,after,row):
  match before row:
    case Nil{} _: {==}
    case L.Invalid{} <> _ _: {==}
    case L.Own{} <> _ L.Absent{}: {==}
    case L.Own{} <> rest L.Pipelined{_}: poison(rest,after,L.Absent{})
    case L.Elsewhere{} <> rest current: poison(rest,after,current)

def L.invalid_anywhere_preserves_the_original_incarnation(before,after,row):
  %poison(before,after,row) : {
    L.publish(L.prepare(List.append(&2,L.Item,before,L.Invalid{} <> after),row),row) == L.publish(_,row) : L.Row}
  {==}
