#lang racket/base
;; Internal: whether the current thread is running a hosted behavior, and the one
;; place this binding waits.
;;
;; C calls a behavior in atomic mode, where no other Racket thread runs, so a wait
;; started there could never end. Every wait goes through `park` or
;; `call-waiting`, and both refuse it. A procedure that commits something before
;; it waits also calls `refuse-wait-in-turn` first, so a refusal leaves nothing
;; behind. A source check in `test/scenarios/waits.rkt` holds the other modules to
;; this.

(require ffi/unsafe/atomic
         "constants.rkt"
         "errors.rkt")

(provide running-turn
         (struct-out turn-context)
         current-turn
         inside-turn?
         refuse-wait-in-turn
         park
         call-waiting)

;; The turn context while a hosted actor's trampoline runs: the opaque
;; `GlowcapHostTurn*`, owning Host, and optional public ingress Session, or #f
;; outside any turn. `session-spawn`/`session-caretaker` read it to pick the
;; turn-time spawn (`glowcap_host_turn_spawn`) over the top-level one, which
;; the host refuses inside a callback; the pump reads it to defer action
;; drains to the enclosing verb's unwind. A thread the behavior starts inherits
;; `running-turn` and may outlive the turn, so the context counts only on the
;; thread that runs it.
(define running-turn (make-parameter #f))
(struct turn-context (turn host session thread) #:transparent)
(define (current-turn)
  (define t (running-turn))
  (and t (eq? (turn-context-thread t) (current-thread)) t))

;; Whether ANY hosted turn is running on this thread. The pump defers action
;; drains while one is (the host refuses the driving verbs inside a callback;
;; everything enqueued flushes when the enclosing call unwinds).
(define (inside-turn?) (and (current-turn) #t))

(define (refuse-wait-in-turn who)
  (when (inside-turn?)
    (raise-glowcap who ERR-INVALID-ARGUMENT
                   "a behavior cannot wait inside its turn; defer the turn or use another thread")))

;; Wait until one of `evts` is ready and return its result, or #f after `ms`
;; milliseconds. With `ms` #f or negative, which is how the library spells no
;; deadline, the wait has no limit. A break ends a `breakable?` wait even when the
;; caller has breaks off. Code in atomic mode outside a turn, such as a callback
;; from C, is refused too.
(define (park who #:ms [ms #f] #:breakable? [breakable? #f] . evts)
  (refuse-wait-in-turn who)
  (when (in-atomic-mode?)
    (raise-glowcap who ERR-INVALID-ARGUMENT "a callback from C cannot wait"))
  (define limit (and ms (>= ms 0) (/ ms 1000.0)))
  (apply (if breakable? sync/timeout/enable-break sync/timeout) limit evts))

;; Return what `proc` returns. `proc` waits for a partner or another thread in a
;; way `park` cannot, such as a C call that returns once the partner answers.
(define (call-waiting who proc)
  (refuse-wait-in-turn who)
  (proc))
