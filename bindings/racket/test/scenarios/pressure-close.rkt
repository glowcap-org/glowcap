#lang racket/base
;; Native TCP pressure-close mechanics. The C suite owns selection from a
;; successfully flushed pressure abort; this witness starts at that disposition.
(require racket/tcp
         "../../private/session.rkt"
         "../../private/session/state.rkt"
         "../../private/session/transport-end.rkt"
         "../../private/async.rkt"
         "../../private/claim.rkt"
         "../../private/constants.rkt"
         "../../private/host.rkt"
         "support.rkt")

(define terminal #"terminal pressure reason")
(for* ([private-custodian? '(#t #f)] [which '(unread armed deadline ordinary)])
  (define listener (tcp-listen 0 4 #t "127.0.0.1"))
  (define-values (_host port _peer _peer-port) (tcp-addresses listener #t))
  (define-values (tr _out)
    (if private-custodian?
        (dial-socket port)
        (let-values ([(socket-in socket-out) (tcp-connect "127.0.0.1" port)])
          (values (port-transport socket-in socket-out) socket-out))))
  (define-values (in out) (tcp-accept listener))
  (define host (make-fresh-host))
  ;; No protocol is fed here. The session supplies its existing reader claim
  ;; and original close deadline, whose ownership is what this test exercises.
  (define c (open-dialed-over host TRANSPORT-TCP "127.0.0.1:1" tr))
  (define reader #f)
  (define reader-error (box #f))
  (define reader-result (box 'pending))
  (dynamic-wind
   void
   (lambda ()
     (expect (terminal-tcp-transport? tr) "native TCP has independent write shutdown")
     (cond
       [(eq? which 'unread)
        (write-bytes (make-bytes 8192) out)
        (flush-output out)]
       [(not (eq? which 'ordinary))
        (define acquired (make-semaphore 0))
        (define claim (async-connection-reader (session-async c)))
        (set! reader
              (thread
               (lambda ()
                 (with-handlers ([exn? (lambda (error) (set-box! reader-error error))])
                   (dynamic-wind
                    (lambda () (expect (take-claim! claim) "the pump owns the sole reader"))
                    (lambda ()
                      (semaphore-post acquired)
                      (set-box! reader-result ((async-transport-read-some! tr) never-evt)))
                    (lambda () (reopen-claim! claim)))))))
        (expect (sync/timeout 2 acquired) "the existing read started")])
     ((async-transport-write-frame! tr) terminal)
     ((async-transport-flush! tr))
     (arm-session-close-deadline! c (if (eq? which 'deadline) 300 2000))
     (define closing
       (thread (lambda () (close-session-transport! c #:after-abort? (not (eq? which 'ordinary))))))
     (define heard
       (within 2 "terminal bytes followed by TCP EOF"
               (lambda () (list (read-bytes (bytes-length terminal) in) (read-byte in)))))
     (expect (equal? heard (list terminal eof)) (format "terminal bytes precede clean EOF: ~s" heard))
     (cond
       [(eq? which 'ordinary)
        (expect (sync/timeout 1 closing) "an ordinary close does not await the peer's write end")]
       [(eq? which 'deadline)
        (expect (sync/timeout 2 closing) "the original deadline ends a silent partner")
        (expect (session-deadline-missed? c) "the existing deadline owns the forced close")]
       [else
        (expect (not (thread-dead? closing)) "the pressure close keeps its receive direction")
        (write-bytes #"late bytes to discard" out)
        (flush-output out)
        (close-output-port out)
        (expect (sync/timeout 2 closing) "EOF ends the discard")
        (expect (not (session-deadline-missed? c)) "a completed discard cancels its deadline")])
     (when reader
       (expect (sync/timeout 2 reader) "the original reader retires before the closer")
       (define error (unbox reader-error))
       (if (eq? which 'deadline)
           (expect (or (eof-object? (unbox reader-result))
                       (and (exn:fail? error) (regexp-match? #rx"input port is closed" (exn-message error))))
                   (format "the deadline's abort ends the pending read: ~s" error))
           (expect (and (not error) (bytes? (unbox reader-result)))
                   (format "the handed-off read completes without failure: ~s" error)))))
   (lambda ()
     ((abortable-transport-abort! tr))
     (when reader (unless (thread-dead? reader) (kill-thread reader)))
     (with-handlers ([exn? void]) (abandon-session! c))
     (with-handlers ([exn? void]) (host-close! host))
     (for ([p (in-list (list in out))]) (tcp-abandon-port p))
     (tcp-close listener))))
(printf "racket test OK: pressure TCP close hands off its reader under the original deadline\n")
