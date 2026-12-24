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
         claim-holder
         take-claim!
         reopen-claim!
         finish-claim!
         claim-change-evt)

;; `state` is #f, the holding thread, or 'done. `taken` is #f, or a semaphore the
;; next take posts, made for a thread that watches an open claim.
(struct claim ([state #:mutable] [taken #:mutable]))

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

;; Take the claim for this thread, or return #f.
(define (take-claim! c)
  (call-as-atomic
   (lambda ()
     (and (claim-open? c)
          (let ([taken (claim-taken c)])
            (set-claim-state! c (current-thread))
            (set-claim-taken! c #f)
            (when taken (semaphore-post taken))
            #t)))))

(define (reopen-claim! c) (set-claim-state! c #f))
(define (finish-claim! c) (set-claim-state! c 'done))

;; Ready once the holder dies, or once some thread takes an open claim. A waiter
;; reads the claim again after either.
(define (claim-change-evt c)
  (call-as-atomic
   (lambda ()
     (define state (claim-state c))
     (cond
       [(thread? state) (thread-dead-evt state)]
       [state never-evt]
       [else
        (unless (claim-taken c) (set-claim-taken! c (make-semaphore 0)))
        (semaphore-peek-evt (claim-taken c))]))))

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
