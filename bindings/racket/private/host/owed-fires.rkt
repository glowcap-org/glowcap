#lang racket/base
;; Internal: the work a Host's drains still owe, kept where any drain finds it.
;;
;; A drain takes an action from the library under the Host lock and runs its
;; listener, dial start, or session retirement after the lock releases. The
;; library no longer holds that work, so a drain that ends in between would lose
;; it. Each such fire is therefore recorded here before the action counts as
;; taken, and two rules decide the rest.
;;
;; A fire belongs to a claim, never to a thread. The claim is the bracket of the
;; drain that will run it, and it ends when that bracket exits for any reason or
;; when its thread dies. A fire whose claim has ended is an orphan, and the next
;; drain adopts it. A live thread that has left its drain therefore owns nothing.
;;
;; A fire's row stays until its thunk returns or raises. A thunk that calls
;; application code spends the row right before that call, and a spent fire never
;; runs again, so the call starts at most once. Everything a thunk does before it
;; spends the row must be safe to run again.
;;
;; A spent row whose runner ended early still counts as an orphan. Other threads
;; may wait for what that runner was doing, so each of them wakes once and looks
;; again. The next drain drops the row.
;;
;; This ledger decides only who runs a fire. The library decided that it is due.

(require ffi/unsafe/atomic
         "../errors.rkt"
         "../kept-thread.rkt")

(provide make-owed-fires
         owe-fire!
         settle-owed-fire!
         adopt-owed-fires!
         owed-fires-orphaned?
         owed-fires-orphan-evt
         current-drain-claim
         own-drain-claim
         drain-claim-deferred
         set-drain-claim-deferred!
         drain-claim-over?
         call-with-drain-claim)

;; `ended` is posted once, when the bracket exits. `exited?` says the same to a
;; reader in atomic mode. `deferred` belongs to `drain-effects.rkt`: it is #f, or
;; what the drains inside this bracket left for its end.
(struct drain-claim (thread ended [exited? #:mutable] [deferred #:mutable]))

;; The claim of the drain this thread is running, or #f. A nested thread that
;; its creator joins inherits it, which is right, because the creator runs what
;; that thread records. Any other thread that inherits it opens its own claim to
;; drain, and a kept thread starts without one.
(define current-drain-claim (make-parameter #f))
(kept-thread-starts-with! current-drain-claim #f)

;; The claim of a bracket this thread itself is inside, or #f. A thread that only
;; inherited the parameter runs none of that bracket.
(define (own-drain-claim)
  (define claim (current-drain-claim))
  (and claim
       (eq? (drain-claim-thread claim) (current-thread))
       (not (drain-claim-exited? claim))
       claim))

(define (drain-claim-over? claim)
  (or (not claim) (drain-claim-exited? claim) (thread-dead? (drain-claim-thread claim))))

;; Run `thunk` as the owner of every fire it records or adopts.
(define (call-with-drain-claim thunk)
  (define claim (drain-claim (current-thread) (make-semaphore 0) #f #f))
  (dynamic-wind
   void
   (lambda () (parameterize ([current-drain-claim claim]) (thunk)))
   (lambda ()
     (start-atomic)
     (set-drain-claim-exited?! claim #t)
     (semaphore-post (drain-claim-ended claim))
     (end-atomic))))

;; `rows` maps an id to its fire until the fire is settled. Ids rise, so they
;; are also the order the fires run in.
(struct owed-fires (rows [next-id #:mutable]))

(define (make-owed-fires) (owed-fires (make-hasheqv) 0))

;; Calling a fire runs its thunk, or nothing once its row is spent or gone. The
;; thunk takes the procedure that spends the row.
(struct owed-fire (ledger id thunk [claim #:mutable] [spent? #:mutable])
  #:property prop:procedure (lambda (fire) (run-owed-fire! fire)))

;; Record `thunk` for `claim` and return its fire. The caller is in the atomic
;; section that takes the action.
(define (owe-fire! ledger thunk #:claim [claim (current-drain-claim)])
  (define id (owed-fires-next-id ledger))
  (define fire (owed-fire ledger id thunk claim #f))
  (set-owed-fires-next-id! ledger (add1 id))
  (hash-set! (owed-fires-rows ledger) id fire)
  fire)

;; Drop the row, because its work is done.
(define (settle-owed-fire! fire)
  (hash-remove! (owed-fires-rows (owed-fire-ledger fire)) (owed-fire-id fire)))

;; A break leaves the row behind it, like a kill. A failure is an outcome.
(define (run-owed-fire! fire)
  (when (and (not (owed-fire-spent? fire))
             (hash-ref (owed-fires-rows (owed-fire-ledger fire)) (owed-fire-id fire) #f))
    (define (spend!) (set-owed-fire-spent?! fire #t))
    (with-handlers ([raised-failure? (lambda (error) (settle-owed-fire! fire) (raise error))])
      ((owed-fire-thunk fire) spend!))
    (settle-owed-fire! fire)))

;; Take over every orphan for the current claim, oldest first, and drop the spent
;; ones.
(define (adopt-owed-fires! ledger)
  (start-atomic)
  (define orphans
    (for/list ([fire (in-list (hash-values (owed-fires-rows ledger)))]
               #:when (drain-claim-over? (owed-fire-claim fire)))
      (if (owed-fire-spent? fire)
          (settle-owed-fire! fire)
          (set-owed-fire-claim! fire (current-drain-claim)))
      fire))
  (end-atomic)
  (sort (filter (lambda (fire) (not (owed-fire-spent? fire))) orphans) < #:key owed-fire-id))

(define (owed-fires-orphaned? ledger)
  (start-atomic)
  (define any?
    (for/or ([fire (in-hash-values (owed-fires-rows ledger))])
      (drain-claim-over? (owed-fire-claim fire))))
  (end-atomic)
  any?)

;; Ready once some fire is an orphan, or #f when no fire is owed. It stays ready
;; until a drain adopts the fire, so a waiter drains before it waits again.
(define (owed-fires-orphan-evt ledger)
  (start-atomic)
  (define claims
    (for/hasheq ([fire (in-hash-values (owed-fires-rows ledger))])
      (values (owed-fire-claim fire) #t)))
  (end-atomic)
  (and (positive? (hash-count claims))
       (apply choice-evt
              (for/list ([claim (in-hash-keys claims)])
                (if claim
                    (choice-evt (semaphore-peek-evt (drain-claim-ended claim))
                                (thread-dead-evt (drain-claim-thread claim)))
                    always-evt)))))

(module+ test
  (require rackunit)

  (define (recorder)
    (define seen '())
    (values (lambda (name) (set! seen (append seen (list name))))
            (lambda () seen)))
  (define (orphan-ready? ledger)
    (define evt (owed-fires-orphan-evt ledger))
    (and evt (sync/timeout 0 evt) #t))
  ;; Adopt what is orphaned and run it, as a drain does.
  (define (drain! ledger)
    (call-with-drain-claim
     (lambda () (for ([fire (in-list (adopt-owed-fires! ledger))]) (fire)))))
  (define (owe-all! ledger names note!)
    (for/list ([name (in-list names)])
      (owe-fire! ledger (lambda (_spend!) (note! name)))))

  (test-case "a fire runs once, inside the claim that recorded it"
    (define ledger (make-owed-fires))
    (define-values (note! seen) (recorder))
    (check-false (owed-fires-orphan-evt ledger))
    (call-with-drain-claim
     (lambda ()
       (define fire (car (owe-all! ledger '(a) note!)))
       (check-false (orphan-ready? ledger))
       (check-equal? (adopt-owed-fires! ledger) '())
       (fire)
       (fire)))
    (check-equal? (seen) '(a))
    (check-false (owed-fires-orphaned? ledger)))

  (test-case "a dead thread's fires pass to the next drain in order"
    (define ledger (make-owed-fires))
    (define-values (note! seen) (recorder))
    (define owing
      (thread
       (lambda ()
         (call-with-drain-claim
          (lambda ()
            (owe-all! ledger '(a b c) note!)
            (sync never-evt))))))
    (let wait () (unless (owed-fires-orphan-evt ledger) (sleep 0) (wait)))
    (check-false (orphan-ready? ledger))
    (define parked (owed-fires-orphan-evt ledger))
    (kill-thread owing)
    (check-not-false (sync/timeout 5 parked))
    (drain! ledger)
    (check-equal? (seen) '(a b c))
    (check-false (owed-fires-orphan-evt ledger)))

  (test-case "a live thread that leaves its drain gives up what it recorded and what it adopted"
    (define ledger (make-owed-fires))
    (define-values (note! seen) (recorder))
    (define (leave-early! body)
      (with-handlers ([exn:fail? void])
        (call-with-drain-claim (lambda () (body) (error "the drain ended early")))))
    (leave-early! (lambda () ((car (owe-all! ledger '(ran recorded) note!)))))
    (check-true (orphan-ready? ledger))
    (leave-early! (lambda () (check-equal? (length (adopt-owed-fires! ledger)) 1)))
    (check-true (orphan-ready? ledger))
    (drain! ledger)
    (check-equal? (seen) '(ran recorded)))

  (test-case "a fire killed or broken before it is spent runs again, and after it does not"
    (define-values (note! seen) (recorder))
    (for ([end! (in-list (list kill-thread break-thread))])
      (define ledger (make-owed-fires))
      (define entered (make-semaphore 0))
      (define again? #f)
      (define (step name)
        (note! name)
        (unless again? (semaphore-post entered) (sync never-evt)))
      (define running
        (thread
         (lambda ()
           (with-handlers ([exn:break? void])
             (call-with-drain-claim
              (lambda ()
                ((owe-fire! ledger (lambda (_spend!) (step 'prepare))))))))))
      (check-not-false (sync/timeout 5 entered))
      (end! running)
      (check-not-false (sync/timeout 5 running))
      (set! again? #t)
      (drain! ledger)
      (check-false (owed-fires-orphaned? ledger))
      (set! again? #f)
      (define starting
        (thread
         (lambda ()
           (with-handlers ([exn:break? void])
             (call-with-drain-claim
              (lambda ()
                ((owe-fire! ledger (lambda (spend!) (spend!) (step 'start))))))))))
      (check-not-false (sync/timeout 5 entered))
      (end! starting)
      (check-not-false (sync/timeout 5 starting))
      ;; Whoever waits for the call that ended wakes once.
      (check-true (orphan-ready? ledger))
      (drain! ledger)
      (check-false (owed-fires-orphan-evt ledger)))
    (check-equal? (seen) '(prepare prepare start prepare prepare start)))

  (test-case "a nested thread's fires belong to the drain that joins it"
    (define ledger (make-owed-fires))
    (call-with-drain-claim
     (lambda ()
       (define fire (call-in-nested-thread (lambda () (owe-fire! ledger void))))
       (check-false (owed-fires-orphaned? ledger))
       (fire)))
    (check-false (owed-fires-orphaned? ledger))))
