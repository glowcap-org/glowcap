#lang racket/base
;; What a Host records when a release or an action fails. A release that can never
;; succeed is recorded once and dropped, and one the Host had no memory for is tried
;; again. No verb hears of either failure, and neither holds back the work behind it.

(require ffi/unsafe
         "../../glowcap.rkt"
         "../../private/session.rkt"
         "../../private/host.rkt"
         "../../private/constants.rkt"
         (only-in "../../private/action.rkt" host-commit!)
         "../../private/errors.rkt"
         "../../private/ffi-shared.rkt"
         (only-in "../../private/host-action-gen.rkt" HOST-ACTION-FAIL HOST-ACTION-SETTLE)
         (only-in "../../private/gc.rkt"
                  discard-host-argument! drain-host-gc! park-vow-release!
                  release-resolver! release-retain!)
         (only-in "../../private/value.rkt" make-ref/internal)
         (only-in "../../private/host/state.rkt" call-with-host host-drain-failing? host-ptr
                  host-retry-tick host-vows)
         (only-in "../../private/promise.rkt" release-vow! session-vow-id)
         "support.rkt")

(define current-memory-retry-ms (test-hook "action.rkt" 'current-memory-retry-ms))
(define host-pump-drain (test-hook "action.rkt" 'host-pump-drain))
(define host-ref-release (test-hook "gc.rkt" 'host-ref-release))
(define host-resolver-abandon (test-hook "gc.rkt" 'host-resolver-abandon))
(define library-dial-failed (test-hook "host.rkt" 'library-dial-failed))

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
  (completes 5 "a Host close" (lambda () (host-close! m))))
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
  (completes 5 "a Host close" (lambda () (host-close! m))))
(printf "racket test OK: a failed action is recorded and the next one runs\n")
;; Section: a settlement this binding cannot read, one whose value has an unknown kind and
;; one whose failure has an unknown result. The vow fails with that error, the Host keeps
;; it once as an action's, and the settlement behind it still arrives.
(define library-drain (unbox host-pump-drain))
(define ((drain-spoiling-first spoil! spoiled?) ptr hooks)
  ;; Every hook is the same arm, and the first one follows the context.
  (define arm (ptr-ref hooks _GlowcapHostPumpArmFn 1))
  (define (spoiling-arm ctx host action progressed)
    (when (and (not (unbox spoiled?))
               (memv (GlowcapHostAction-kind action) (list HOST-ACTION-SETTLE HOST-ACTION-FAIL)))
      (spoil! action)
      (set-box! spoiled? #t))
    (arm ctx host action progressed))
  (define spoiling (function-ptr spoiling-arm _GlowcapHostPumpArmFn))
  (begin0 (library-drain ptr (make-GlowcapHostPumpHooks #f spoiling spoiling spoiling
                                                        spoiling spoiling))
          (void/reference-sink hooks spoiling-arm spoiling)))
(for ([method (in-list '(answer fail))]
      [spoil! (in-list
               (list (lambda (action)
                       (set-GlowcapArgument-kind! (GlowcapHostAction-value action) #xFFFF))
                     (lambda (action) (set-GlowcapHostAction-result! action ERR-IO))))])
  (define m (make-fresh-host))
  (define actor
    (host-spawn m (lambda (method . _args) (if (eq? method 'fail) (error "refused") 7))))
  (define spoiled? (box #f))
  (set-box! host-pump-drain (drain-spoiling-first spoil! spoiled?))
  (define unread (host-send-promise m actor method))
  (define outcome (within 5 "a settlement nobody could read" (lambda () (host-await m unread))))
  (define behind (within 5 "the settlement behind" (lambda () (host-send m actor 'answer))))
  (set-box! host-pump-drain library-drain)
  (expect (unbox spoiled?) "no settlement was spoiled")
  (expect (and (exn:fail:glowcap? outcome) (= (exn:fail:glowcap-code outcome) ERR-INTERNAL))
          (format "a vow whose ~a could not be read fails: ~s" method outcome))
  (expect (equal? behind 7) (format "an unread ~a held back the one behind it: ~s" method behind))
  (define recorded (recorded-operations m))
  (expect (equal? recorded '("host.action"))
          (format "an unread ~a is one record, an action's: ~s" method recorded))
  (completes 5 "a Host close" (lambda () (host-close! m))))
(printf "racket test OK: a settlement that cannot be read fails its vow\n")

;; Section: the Host has no memory for two tries of a release, and nothing else happens on
;; it. The release is tried again at the retry interval until the Host takes it, both for
;; a retain given back at once and for one from the queue.
(define library-release (unbox host-ref-release))
(define retry-ms 20)
(for ([release! (in-list
                 (list (lambda (m) (call-with-host m (lambda () (release-retain! m unknown-id))))
                       (lambda (m)
                         (discard-host-argument! m (make-ref/internal unknown-id))
                         (drain-host-gc! m))))]
      [what (in-list '("given back" "queued"))])
  (define m (make-fresh-host))
  (void (host-retain-reference m (host-spawn m void)))
  (define tries '())
  (define taken (make-semaphore 0))
  (set-box! host-ref-release
            (lambda (_ptr _reference _count)
              (set! tries (cons (current-inexact-monotonic-milliseconds) tries))
              (cond
                [(< (length tries) 3) ERR-INTERNAL]
                [else (semaphore-post taken) OK])))
  (define paused?
    (parameterize ([current-memory-retry-ms retry-ms])
      (release! m)
      (unbox (host-drain-failing? m))))
  (await (format "the release of a ~a retain on an idle Host" what) taken)
  (set-box! host-ref-release library-release)
  (for ([later (in-list tries)] [earlier (in-list (cdr tries))])
    (expect (>= (- later earlier) retry-ms)
            (format "a ~a release was tried again after ~a ms" what (- later earlier))))
  (expect (not paused?) (format "a ~a release that waits paused the Host's actions" what))
  (define recorded (recorded-operations m))
  (expect (null? recorded) (format "a release tried again fails nothing: ~s" recorded))
  (completes 5 "a Host close" (lambda () (host-close! m))))
(printf "racket test OK: an idle Host tries a refused release again\n")

;; Section: an application gives a capability back, and the Host has no memory for it once
;; or refuses it for good. The verb raises neither, and the capability is spent.
(for ([refusal (in-list (list ERR-INTERNAL ERR-INVALID-ARGUMENT))]
      [records (in-list '(() ("host.release")))])
  (define m (make-fresh-host))
  (define held (host-retain-reference m (host-spawn m void)))
  (define tries 0)
  (define taken (make-semaphore 0))
  (set-box! host-ref-release
            (lambda arguments
              (set! tries (add1 tries))
              (cond
                [(= tries 1) refusal]
                [else (begin0 (apply library-release arguments) (semaphore-post taken))])))
  (define released
    (parameterize ([current-memory-retry-ms retry-ms])
      (within 5 "giving a capability back" (lambda () (host-release-reference! m held)))))
  (expect (void? released)
          (format "a release refused with ~a raises nothing: ~s" refusal released))
  (when (= refusal ERR-INTERNAL) (await "the second try of the release" taken))
  (sync-idle!)
  (set-box! host-ref-release library-release)
  (expect (= tries (if (= refusal ERR-INTERNAL) 2 1))
          (format "a release refused with ~a was made ~a times" refusal tries))
  (define recorded (recorded-operations m))
  (expect (equal? recorded records)
          (format "a release refused with ~a leaves ~s on its Host" refusal recorded))
  (failing #rx"already released" (host-release-reference! m held))
  (expect (void? (within 5 "a Host close" (lambda () (host-close! m)))) "the Host closes cleanly"))
(printf "racket test OK: giving a capability back raises no refusal of the library\n")

;; Section: the Host has no memory for two reports of a failed dial. The report is repeated
;; at the retry interval until the Host takes it, and then the waiting call fails.
(let ()
  (define m (make-fresh-host))
  (define report (unbox library-dial-failed))
  (define tries '())
  (define refusing
    (make-byte-connector (list TRANSPORT-TCP) (lambda _args (error "no route"))))
  (set-box! library-dial-failed
            (lambda arguments
              (set! tries (cons (current-inexact-monotonic-milliseconds) tries))
              (if (< (length tries) 3) ERR-INTERNAL (apply report arguments))))
  (define outcome
    (parameterize ([current-memory-retry-ms 50])
      (within 5 "a call whose failed dial waits for memory"
              (lambda ()
                (host-enliven m "ocapn://127.0.0.1%3A1.tcp/s/c3Zj" #:connector refusing)))))
  (set-box! library-dial-failed report)
  (expect (glowcap-exporter-unreachable? outcome)
          (format "a call whose dial failed says so: ~s" outcome))
  (expect (= (length tries) 3) (format "the dial was reported ~a times" (length tries)))
  (for ([later (in-list tries)] [earlier (in-list (cdr tries))])
    (expect (>= (- later earlier) 50)
            (format "a refused dial report came again after ~a ms" (- later earlier))))
  (completes 5 "a Host close" (lambda () (host-close! m))))
(printf "racket test OK: a dial report the Host had no memory for is repeated\n")

;; Section: the Host never has memory for the report of a failed dial. The report waits on
;; the Host's one timer, and a close that cancels the dial ends that wait at once.
(let ()
  (define m (make-fresh-host))
  (define report (unbox library-dial-failed))
  (define reported (make-semaphore 0))
  (define refusing
    (make-byte-connector (list TRANSPORT-TCP) (lambda _args (error "no route"))))
  (set-box! library-dial-failed (lambda _arguments (semaphore-post reported) ERR-INTERNAL))
  (parameterize ([current-memory-retry-ms 60000])
    (void
     (thread
      (lambda ()
        (failing ERR-CLOSED
          (host-enliven m "ocapn://127.0.0.1%3A1.tcp/s/c3Zj" #:connector refusing)))))
    (await "a refused dial report" reported))
  (sync-idle!)
  (expect (unbox (host-retry-tick m)) "a refused dial report waits on a clock of its own")
  (define closed (within 5 "a Host close over a refused dial report" (lambda () (host-close! m))))
  (set-box! library-dial-failed report)
  (expect (void? closed) (format "a close over a refused dial report: ~s" closed)))
(printf "racket test OK: a close ends the wait of a dial report\n")

;; Section: a Host keeps a release while its drain fails too. One timer tries both, the
;; drain first, so an interval never holds two rounds. Only the drain is a failure.
(let ()
  (define m (make-fresh-host))
  (define events '())
  (define taken (make-semaphore 0))
  (define (note! kind)
    (set! events (cons (cons kind (current-inexact-monotonic-milliseconds)) events))
    (for/sum ([event (in-list events)]) (if (eq? (car event) kind) 1 0)))
  (set-box! host-ref-release
            (lambda (_ptr _reference _count)
              (cond
                [(< (note! 'release) 3) ERR-INTERNAL]
                [else (semaphore-post taken) OK])))
  (set-box! host-pump-drain
            (lambda (ptr hooks)
              (if (and (ptr-equal? ptr (host-ptr m)) (< (note! 'drain) 3))
                  (values ERR-INTERNAL 0 0)
                  (library-drain ptr hooks))))
  ;; The drain fails halfway through the wait the release began.
  (parameterize ([current-memory-retry-ms 200])
    (call-with-host m (lambda () (release-retain! m unknown-id)))
    (sleep 0.1)
    (host-commit! m void))
  (await "the release of a Host whose drain fails" taken)
  (set-box! host-ref-release library-release)
  (set-box! host-pump-drain library-drain)
  (define rounds (for/list ([event (in-list (reverse events))] [_ (in-range 6)]) event))
  (expect (equal? (map car rounds) '(release drain drain release drain release))
          (format "one timer tries the drain and then the release: ~s" rounds))
  (expect (>= (- (cdr (list-ref rounds 4)) (cdr (list-ref rounds 2))) 200)
          (format "two rounds came within one interval: ~s" rounds))
  (define recorded (recorded-operations m))
  (expect (equal? recorded '("host.drain"))
          (format "only the failed drain is recorded: ~s" recorded))
  (completes 5 "a Host close" (lambda () (host-close! m))))
(printf "racket test OK: one timer tries a failed drain and a kept release\n")

;; Section: a worker gives up a deferred answer the Host has no memory to end. The Host
;; tries again at its retry interval and records nothing, and the caller then hears the
;; reason. An answer the Host never minted is refused for good and recorded once.
(parameterize ([current-memory-retry-ms 20])
  (define m (make-fresh-host))
  (define parked #f)
  (define worker (host-spawn m (lambda _ (set! parked (host-defer-turn m)) (void))))
  (define waiting (host-send-promise m worker 'work))
  (define library-abandon (unbox host-resolver-abandon))
  (define tries 0)
  (set-box! host-resolver-abandon
            (lambda arguments
              (set! tries (add1 tries))
              (if (<= tries 2) ERR-INTERNAL (apply library-abandon arguments))))
  (define gave-up
    (within 5 "giving up a deferred answer" (lambda () (resolver-abandon! parked "worker dropped"))))
  (expect (void? gave-up) (format "an abandon that waits for memory raises nothing: ~s" gave-up))
  (define heard (within 5 "the abandoned answer" (lambda () (host-await m waiting))))
  (set-box! host-resolver-abandon library-abandon)
  (expect (and (exn:fail? heard) (regexp-match? #rx"worker dropped" (exn-message heard)))
          (format "the caller of an abandoned answer hears why: ~s" heard))
  (expect (= tries 3) (format "an abandon refused twice was made ~a times" tries))
  (define silent (recorded-operations m))
  (expect (null? silent) (format "an abandon that waits for memory is no failure: ~s" silent))
  (release-resolver! m unknown-id "unknown")
  (drain-host-gc! m)
  (define recorded (recorded-operations m))
  (expect (equal? recorded '("host.release"))
          (format "an abandon refused for good is one record: ~s" recorded))
  (expect (void? (within 5 "a Host close" (lambda () (host-close! m)))) "the Host closes cleanly"))
(printf "racket test OK: an abandoned answer is given up when the Host has memory\n")
