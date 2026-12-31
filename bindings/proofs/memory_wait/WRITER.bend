import Base

# The writer owns one pass. A fresh FLUSH requests the next pass even
# when it also wakes a take in the current one. The retry tick belongs
# to the Host. Time and the tick are independent of pass numbers.
type WriterEvent is Data:
  WriterFlush{}
  WriterTick{}
  WriterRefused{}

type WriterPass is Data:
  WriterPass{waiting: Bool, next: Bool, tick: Nat}

def step(+event: WriterEvent, +pass: WriterPass) -> WriterPass:
  match event pass:
    case WriterFlush{} WriterPass{_, _, t}: WriterPass{False{}, True{}, t}
    case WriterTick{} WriterPass{_, next, t}: WriterPass{False{}, next, 1n+t}
    case WriterRefused{} WriterPass{_, next, t}: WriterPass{True{}, next, t}

law a_flush_retries_the_take_and_keeps_the_next_pass:
  for +next: Bool
  for +t: Nat
  {step(WriterFlush{}, WriterPass{True{}, next, t}) == WriterPass{False{}, True{}, t} : WriterPass}

law a_new_refusal_cannot_spend_the_same_flush:
  for +t: Nat
  {step(WriterRefused{}, step(WriterFlush{}, WriterPass{True{}, False{}, t})) == WriterPass{True{}, True{}, t} : WriterPass}

law the_tick_retries_a_take_even_without_a_flush:
  for +next: Bool
  for +t: Nat
  {step(WriterTick{}, WriterPass{True{}, next, t}) == WriterPass{False{}, next, 1n+t} : WriterPass}

def a_flush_retries_the_take_and_keeps_the_next_pass(next, t): {==}
def a_new_refusal_cannot_spend_the_same_flush(t): {==}
def the_tick_retries_a_take_even_without_a_flush(next, t): {==}

# Measuring the wait can itself deliver a FLUSH. Registration is the
# refusal transition, and must happen before any delivery in that call.
def deliver(n: Nat, pass: WriterPass) -> WriterPass:
  match n:
    case 0n: pass
    case 1n+m: deliver(m, step(WriterFlush{}, pass))

def measure(n: Nat, pass: WriterPass) -> WriterPass:
  deliver(n, step(WriterRefused{}, pass))

law even_an_eager_flush_wakes_the_registered_take:
  for +n: Nat
  for +pass: WriterPass
  {measure(1n+n, pass) == step(WriterFlush{}, pass) : WriterPass}

law without_a_new_flush_the_writer_waits_for_the_tick:
  for +next: Bool
  for +tick: Nat
  {measure(0n, WriterPass{False{}, next, tick}) == WriterPass{True{}, next, tick} : WriterPass}

def even_an_eager_flush_wakes_the_registered_take(n, pass):
  match n pass:
    case 0n WriterPass{_, _, _}: {==}
    case 1n+m WriterPass{_, _, t}: even_an_eager_flush_wakes_the_registered_take(m, WriterPass{False{}, True{}, t})

def without_a_new_flush_the_writer_waits_for_the_tick(next, tick): {==}
