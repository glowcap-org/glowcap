#lang racket/base
;; A thread that uses a byte-fed session is ended at a chosen point: between a
;; verb and its flush, inside a read, or before it resumes held input. The session
;; carries on, or it ends where every other thread sees the end.

(require "../../glowcap.rkt"
         (only-in "../../private/async.rkt"
                  async-connection-tail-resumed? async-transport async-transport-write-frame!
                  async-transport-flush! async-transport-read-some! async-transport-close!)
         (only-in "../../private/host/state.rkt" host-lock-waiter?)
         (only-in "../../private/promise.rkt" session-far-send session-vow-listen!)
         (only-in "../../private/pump.rkt" pump-read-once!)
         (only-in "../../private/session/state.rkt" session-async session-closed? session-released?)
         "support.rkt")

(define ends (list (cons "killed" kill-thread) (cons "broken" break-thread)))

(define ((quietly thunk))
  (with-handlers ([exn:break? void] [exn:fail? void]) (thunk)))

;; `inner` with `write-frame!` and `read-some!` replaced.
(define (rewrap inner #:write [write! (async-transport-write-frame! inner)]
                #:read [read! (async-transport-read-some! inner)])
  (async-transport write! (async-transport-flush! inner) read! (async-transport-close! inner)))

;; Section: a thread is ended as soon as its send has committed, while another
;; thread holds the Host lock. The frame still leaves, and the session stays live.
;; Only frames that carry this send's own method count, because the fetch before it
;; may leave a frame of its own.
(for ([end (in-list ends)])
  (define written (make-semaphore 0))
  (with-socket-pair
    #:wrap
    (lambda (inner)
      (rewrap inner #:write (lambda (frame)
                              ((async-transport-write-frame! inner) frame)
                              (when (regexp-match? #rx#"note" frame) (semaphore-post written)))))
    (lambda (dialed dialer sink _partner _out)
      (sync-idle!)
      (define-values (sending let-go!)
        (pause-after-lock dialer (quietly (lambda () (session-far-send dialed sink 'note '() #f)))))
      (expect (not (semaphore-try-wait? written)) "the frame left before the sender ended")
      ((cdr end) sending)
      (let-go!)
      (await (format "the end of a ~a sender" (car end)) sending)
      (await (format "the frame of a ~a sender" (car end)) written)
      (expect (not (session-closed? dialed)) (format "a ~a sender ended its session" (car end)))
      (expect (equal? #t (within 5 "a later send" (lambda () (session-send dialed sink 'ask))))
              "a later send did not answer")
      (void (within 5 "the Host close" (lambda () (host-close! dialer)))))))
(printf "racket test OK: an ended sender leaves its frame to be written\n")

;; Section: the only thread left watches the session's end, and it was parked
;; before the reader was killed inside a read. It ends the session.
(define (with-cut-reader use)
  (define cut? #f)
  (define reads (make-semaphore 0))
  (with-socket-pair
    #:wrap
    (lambda (inner)
      (rewrap inner #:read (lambda (wake)
                             (cond
                               [cut? (semaphore-post reads) (sync never-evt)]
                               [else ((async-transport-read-some! inner) wake)]))))
    (lambda (dialed dialer _sink _partner _out)
      (set! cut? #t)
      (define reader (thread (quietly (lambda () (session-serve dialed)))))
      (await "the read" reads)
      (use dialed dialer reader)
      (expect (session-released? dialed) "a killed reader left its session unreleased")
      (expect (not (semaphore-try-wait? reads)) "a thread read on after a killed reader")
      (void (within 5 "the Host close" (lambda () (host-close! dialer)))))))

(define (outcome-of thunk)
  (with-handlers ([exn:fail? exn-message]) (thunk) 'returned))

(with-cut-reader
  (lambda (dialed _dialer reader)
    (define seen (make-channel))
    (void (thread (lambda () (channel-put seen (outcome-of (lambda () (session-wait-closed dialed)))))))
    (sync-idle!)
    (kill-thread reader)
    (define outcome (await "the end a passive watcher waits for" seen))
    (expect (and (string? outcome) (regexp-match? #rx"ended during a read" outcome))
            (format "the watcher of a killed reader's session saw ~s" outcome))))
(printf "racket test OK: a passive watcher ends the session of a killed reader\n")

;; Section: a thread serves a session whose reader was killed. It cannot know what
;; that read took, so it ends the session and never reads.
(with-cut-reader
  (lambda (dialed _dialer reader)
    (kill-thread reader)
    (define outcome
      (within 5 "a serve after a killed reader"
              (lambda () (outcome-of (lambda () (session-serve dialed))))))
    (expect (and (string? outcome) (regexp-match? #rx"ended during a read" outcome))
            (format "a serve after a killed reader answered ~s" outcome))))
(printf "racket test OK: nobody reads on after a killed reader\n")

;; Section: the first thread to find a killed reader is itself ended while it
;; waits for the Host lock. The next caller finishes the end.
(for ([end (in-list ends)])
  (with-cut-reader
    (lambda (dialed dialer reader)
      (kill-thread reader)
      (define let-go! (hold-host-lock dialer))
      (define finding (thread (quietly (lambda () (session-wait-closed dialed)))))
      (sync-idle!)
      (expect (host-lock-waiter? dialer finding) "the finder did not stop at the Host lock")
      ((cdr end) finding)
      (let-go!)
      (await (format "the end of a ~a finder" (car end)) finding)
      (define outcome
        (within 5 "a serve after a killed reader"
                (lambda () (outcome-of (lambda () (session-serve dialed))))))
      (expect (and (string? outcome) (regexp-match? #rx"ended during a read" outcome))
              (format "a serve after a ~a finder answered ~s" (car end) outcome)))))
(printf "racket test OK: a killed reader's session ends whoever finds it\n")

;; Section: a thread is ended before the Host takes the resume of the input it
;; holds. The next reader still owes that resume.
(for ([end (in-list ends)])
  (with-socket-pair
    (lambda (dialed dialer sink _partner _out)
      (define resumed? (async-connection-tail-resumed? (session-async dialed)))
      (set-box! resumed? #f)
      ;; The reader first takes the lock to see that the session is open.
      (define-values (resuming let-go!)
        (pause-after-lock dialer (quietly (lambda () (pump-read-once! dialed never-evt)))))
      ((cdr end) resuming)
      (await (format "the end of a ~a reader" (car end)) resuming)
      (expect (not (unbox resumed?)) (format "a ~a reader spent a resume it never made" (car end)))
      (let-go!)
      (expect (equal? #t (within 5 "a later send" (lambda () (session-send dialed sink 'ask))))
              "a later send did not answer")
      (expect (unbox resumed?) "the next reader did not resume the held input")
      (void (within 5 "the Host close" (lambda () (host-close! dialer)))))))
(printf "racket test OK: an ended reader leaves held input to the next one\n")

;; Section: a behavior starts a thread, and the reader that ran the behavior is
;; then busy in a listener. The started thread runs the listeners of its own drain.
(let ()
  (define go (make-semaphore 0))
  (define busy (make-semaphore 0))
  (define finish (make-semaphore 0))
  (define heard (make-semaphore 0))
  (define started #f)
  (define (make-sink exporter)
    (define answering (host-spawn exporter (lambda _ #t)))
    (define (listen-for-answer listener)
      (session-vow-listen! (host-send-promise exporter answering 'ask) (lambda _ (listener))))
    (lambda (method . _args)
      (when (eq? method 'start)
        (set! started
              (thread
               (lambda ()
                 (semaphore-wait go)
                 (listen-for-answer (lambda () (semaphore-post heard))))))
        (listen-for-answer (lambda () (semaphore-post busy) (semaphore-wait finish))))
      #t))
  (with-socket-pair
    #:sink make-sink
    (lambda (dialed dialer sink _partner _out)
      (define v (session-send-promise dialed sink 'start))
      (await "the listener that keeps the reader busy" busy)
      (semaphore-post go)
      (await "the thread a behavior started" started)
      (await "the listener of a thread a behavior started" heard)
      (semaphore-post finish)
      (expect (equal? #t (within 5 "the answer" (lambda () (session-await dialed v))))
              "the behavior did not answer")
      (void (within 5 "the Host close" (lambda () (host-close! dialer)))))))
(printf "racket test OK: a thread a behavior starts runs its own drains\n")
;; Section: a reader runs a listener that blocks, and is broken there. The break ends
;; the listener, the session stays live, and the next thread runs the listener behind
;; it. A second thread waited on the session throughout, and reads on for its answer.
(let ()
  (define entered (make-semaphore 0))
  (define heard (make-semaphore 0))
  (define late #f)
  (define ((make-sink exporter) method . _args)
    (cond
      [(eq? method 'late) (set! late (host-defer-turn exporter)) (void)]
      [else #t]))
  (with-socket-pair
    #:sink make-sink
    (lambda (dialed dialer sink _partner _out)
      (define awaited (session-send-promise dialed sink 'late))
      (define asked (session-send-promise dialed sink 'ask))
      (session-vow-listen! asked (lambda _ (semaphore-post entered) (sync never-evt)))
      (session-vow-listen! asked (lambda _ (semaphore-post heard)))
      (define broken (make-semaphore 0))
      (define reading
        (thread (lambda ()
                  (with-handlers ([exn:break? (lambda (_) (semaphore-post broken))])
                    (session-serve dialed)))))
      (await "the listener that blocks its reader" entered)
      (define waiting (thread (lambda () (session-await dialed awaited))))
      (sync-idle!)
      (expect (not (thread-dead? waiting)) "the second thread did not wait")
      (break-thread reading)
      (await "the break of a blocked listener" broken)
      (await "the listener behind a broken one" heard)
      (resolver-fulfill! late "late")
      (await "the answer for the thread that waited" waiting)
      (expect (not (session-closed? dialed)) "a broken listener ended its session")
      (void (within 5 "the Host close" (lambda () (host-close! dialer)))))))
(printf "racket test OK: a break ends a listener that blocks its reader\n")

;; Section: a reader is broken inside its read, catches the break, and lives on, while
;; a second thread waits for the session. The end of the read is all that tells the
;; second thread, and it reads on.
(let ()
  (define late #f)
  (define ((make-sink exporter) . _args) (set! late (host-defer-turn exporter)) (void))
  (with-socket-pair
    #:sink make-sink
    (lambda (dialed dialer sink _partner _out)
      (define awaited (session-send-promise dialed sink 'late))
      (define broken (make-semaphore 0))
      (define reading
        (thread (lambda ()
                  (with-handlers ([exn:break? (lambda (_) (semaphore-post broken) (sync never-evt))])
                    (session-serve dialed)))))
      (sync-idle!)
      (define waiting (thread (lambda () (session-await dialed awaited))))
      (sync-idle!)
      (break-thread reading)
      (await "the break of a reader" broken)
      (resolver-fulfill! late "late")
      (await "the answer for the thread that waited" waiting)
      (void (within 5 "the Host close" (lambda () (host-close! dialer)))))))
(printf "racket test OK: a broken reader leaves the reading to a thread that waits\n")
