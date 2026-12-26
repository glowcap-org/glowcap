#lang racket/base
;; Internal: one job that one thread does at a time, and that a dead thread
;; cannot hold.
;;
;; A claim is open, held by a thread, or done. Whoever takes it does the job and
;; then finishes the claim, or opens it again. A holder whose thread died gives
;; the claim up, so the next caller takes it and repeats the job. Each step of a
;; claimed job must therefore be safe to run again. A broken holder still lives,
;; so it must finish or reopen the claim itself.
;;
;; Every change is one short atomic section, so a kill lands before it or after.

(require ffi/unsafe/atomic)

(provide make-claim
         claim-open?
         claim-taken?
         claim-abandoned?
         take-claim!
         take-or-watch-claim!
         reopen-claim!
         finish-claim!
         claim-change-evt)

;; `state` is #f, the holding thread, or 'done. `changed` is #f, or a semaphore the
;; next change posts, made for a thread that watches the claim.
(struct claim ([state #:mutable] [changed #:mutable]))

(define (make-claim) (claim #f #f))

(define (claim-holder c)
  (define state (claim-state c))
  (and (thread? state) state))

;; Whether the holder died before it finished.
(define (claim-abandoned? c)
  (define holder (claim-holder c))
  (and holder (thread-dead? holder)))

;; Whether a caller may take it now.
(define (claim-open? c) (or (not (claim-state c)) (claim-abandoned? c)))

;; Whether some thread ever took it and has not opened it again.
(define (claim-taken? c) (and (claim-state c) #t))

;; Enter `state` and wake every thread that watched the one before it.
(define (change-claim! c state)
  (call-as-atomic
   (lambda ()
     (define changed (claim-changed c))
     (set-claim-state! c state)
     (set-claim-changed! c #f)
     (when changed (semaphore-post changed)))))

;; Take the claim for this thread, or return #f.
(define (take-claim! c)
  (call-as-atomic
   (lambda ()
     (and (claim-open? c)
          (begin (change-claim! c (current-thread)) #t)))))

;; Take the claim for this thread and return #t, or return the event of its next
;; change. A caller that would wait for the claim uses this, because the event
;; belongs to the moment of the attempt. An event read after a failed attempt could
;; miss the change that opened the claim in between.
(define (take-or-watch-claim! c)
  (call-as-atomic
   (lambda () (or (take-claim! c) (claim-change-evt c)))))

(define (reopen-claim! c) (change-claim! c #f))
(define (finish-claim! c) (change-claim! c 'done))

;; Ready once the claim is taken, opened again, or finished, or once its holder
;; dies. A finished claim never changes. A watcher that does not want the claim
;; reads this before the state it checks, and reads the claim again afterward.
(define (claim-change-evt c)
  (call-as-atomic
   (lambda ()
     (define state (claim-state c))
     (cond
       [(eq? state 'done) never-evt]
       [else
        (unless (claim-changed c) (set-claim-changed! c (make-semaphore 0)))
        (define changed (semaphore-peek-evt (claim-changed c)))
        (if state (choice-evt changed (thread-dead-evt state)) changed)]))))

(module+ test
  (require rackunit)

  ;; Take `c` on a thread that keeps it until the thread is killed.
  (define (hold! c)
    (define took (make-semaphore 0))
    (define holder
      (thread (lambda () (when (take-claim! c) (semaphore-post took)) (sync never-evt))))
    (check-not-false (sync/timeout 5 took))
    holder)

  (test-case "one live thread holds a claim, and a finished one is never taken again"
    (define c (make-claim))
    (check-true (claim-open? c))
    (check-true (take-claim! c))
    (check-false (take-claim! c))
    (check-false (claim-open? c))
    (reopen-claim! c)
    (check-true (take-claim! c))
    (finish-claim! c)
    (check-false (take-claim! c))
    (check-true (claim-taken? c)))

  (test-case "every change wakes the threads that watched the claim before it"
    (define c (make-claim))
    (for ([change! (in-list (list take-claim! reopen-claim! take-claim! finish-claim!))])
      (define watched (claim-change-evt c))
      (check-false (sync/timeout 0 watched))
      (change! c)
      (check-not-false (sync/timeout 0 watched)))
    (check-false (sync/timeout 0 (claim-change-evt c))))

  (test-case "a failed attempt answers the event of the change that opens the claim"
    (define c (make-claim))
    (check-true (take-claim! c))
    (define refused (take-or-watch-claim! c))
    (check-true (evt? refused))
    (check-false (sync/timeout 0 refused))
    (reopen-claim! c)
    (check-not-false (sync/timeout 0 refused))
    (check-eq? (take-or-watch-claim! c) #t))

  (test-case "a dead holder's claim passes to the next caller"
    (define c (make-claim))
    (define watched (claim-change-evt c))
    (check-false (sync/timeout 0 watched))
    (define holder (hold! c))
    (check-not-false (sync/timeout 5 watched))
    (check-false (take-claim! c))
    (define dying (claim-change-evt c))
    (kill-thread holder)
    (check-not-false (sync/timeout 5 dying))
    (check-true (claim-abandoned? c))
    (check-true (take-claim! c))
    (check-false (claim-abandoned? c))))
