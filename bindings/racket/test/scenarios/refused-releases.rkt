#lang racket/base
;; What a Host records when a release or an action fails. A release that can never
;; succeed is recorded once and dropped. No verb hears of either failure, and neither
;; holds back the work behind it.

(require "../../glowcap.rkt"
         "../../private/session.rkt"
         "../../private/host.rkt"
         "../../private/constants.rkt"
         (only-in "../../private/gc.rkt" discard-host-argument! drain-host-gc! park-vow-release! release-retain!)
         (only-in "../../private/value.rkt" make-ref/internal)
         (only-in "../../private/host/state.rkt" call-with-host host-vows)
         (only-in "../../private/promise.rkt" release-vow! session-vow-id)
         "support.rkt")

(define unknown-id #xFFFFFFFFFFFF)
(define (recorded-operations m) (map failure-event-operation (host-take-failures! m)))

;; Section: a reference the Host never minted is refused for good, both at once and from
;; the queue. The vow behind it is released, the next verb answers, and no later drain
;; repeats a record.
(let ()
  (define m (make-fresh-host))
  (define actor (host-spawn m (lambda _ (host-defer-turn m) (void))))
  (define echo (host-spawn m (lambda (_method n) n)))
  (define waiting (host-send-promise m actor 'wait))
  (call-with-host m (lambda () (release-retain! m unknown-id)))
  (discard-host-argument! m (make-ref/internal unknown-id))
  (park-vow-release! m (session-vow-id waiting) (box #t))
  (drain-host-gc! m)
  (expect (not (hash-ref (host-vows m) (session-vow-id waiting) #f))
          "a refused release held back the one behind it")
  (expect (equal? (host-send m echo 'echo 3) 3) "a verb answers after a refused release")
  (drain-host-gc! m)
  (define recorded (recorded-operations m))
  (expect (equal? recorded '("host.release" "host.release"))
          (format "each refused release is recorded once: ~s" recorded))
  (expect (void? (within 5 "a Host close" (lambda () (host-close! m)))) "the Host closes cleanly"))
(printf "racket test OK: a release refused for good is recorded once and dropped\n")

;; Section: a behavior releases a vow. The Host refuses that inside a turn, so the release
;; is made once the turn has ended.
(let ()
  (define m (make-fresh-host))
  (define actor (host-spawn m (lambda _ (host-defer-turn m) (void))))
  (define waiting (host-send-promise m actor 'wait))
  (define releaser (host-spawn m (lambda _ (release-vow! waiting) "released")))
  (expect (equal? (host-send m releaser 'release) "released") "a turn releases a vow")
  (drain-host-gc! m)
  (expect (not (hash-ref (host-vows m) (session-vow-id waiting) #f))
          "a vow released inside a turn was never released")
  (define recorded (recorded-operations m))
  (expect (null? recorded) (format "a release that waited for its turn fails nothing: ~s" recorded))
  (void (within 5 "a Host close" (lambda () (host-close! m)))))
(printf "racket test OK: a vow released inside a turn is released after it\n")

;; Section: one action a drain took fails, here because its vow's row is not a vow. The
;; Host keeps the failure as an action's, and the action behind it still runs.
(let ()
  (define m (make-fresh-host))
  (define echo (host-spawn m (lambda (_method n) n)))
  ;; Both answers settle in the drain that follows this turn.
  (define behind #f)
  (define sender
    (host-spawn m (lambda _
                    (define broken (host-send-promise m echo 'echo 1))
                    (hash-set! (host-vows m) (session-vow-id broken) (make-weak-box 'no-vow))
                    (set! behind (host-send-promise m echo 'echo 7))
                    (void))))
  (host-send m sender 'send)
  (define answer (within 5 "the action behind" (lambda () (host-await m behind))))
  (expect (equal? answer 7) (format "a failed action held back the one behind it: ~s" answer))
  (define recorded (recorded-operations m))
  (expect (equal? recorded '("host.action")) (format "a failed action is one record: ~s" recorded))
  (void (within 5 "a Host close" (lambda () (host-close! m)))))
(printf "racket test OK: a failed action is recorded and the next one runs\n")
