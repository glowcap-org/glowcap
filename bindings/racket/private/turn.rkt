#lang racket/base
;; Internal: whether the current thread is running a hosted behavior, and the
;; refusal every wait makes when it is.
;;
;; C calls a behavior in atomic mode, where no other Racket thread runs. A wait
;; started there could never end, so each procedure that may wait calls
;; `refuse-wait-in-turn` first, before it commits anything.

(require "constants.rkt"
         "errors.rkt")

(provide running-turn
         (struct-out turn-context)
         current-turn
         inside-turn?
         refuse-wait-in-turn)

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
