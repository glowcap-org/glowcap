#lang racket/base
;; A dialed transport whose reads are whole-frame C calls must still end its
;; handshake at the deadline. The acceptor here takes the connection and never
;; writes, so only the deadline can end the dial.

(require "../../glowcap.rkt"
         "../../glowcap-inproc.rkt"
         "../../private/constants.rkt"
         "support.rkt")

(define nl (make-inproc-netlayer))
(define listener (inproc-netlayer-listen nl "silent"))
(define accepted (make-channel))
(define acceptor (thread (lambda () (channel-put accepted (inproc-listener-accept listener)))))
(define dialed (make-channel))
(define dialer
  (thread
   (lambda ()
     (channel-put dialed
                  (with-handlers ([exn? values])
                    (open-test-session (inproc-locator "silent")
                                       #:connector (inproc-connector nl)
                                       #:handshake-timeout-ms 200))))))
(define silent (sync/timeout 5 accepted))
(expect silent "the in-process listener accepted the dial")
(define outcome (sync/timeout 5 dialed))
(expect (and (exn:fail:glowcap? outcome) (= (exn:fail:glowcap-code outcome) ERR-TIMEOUT))
        (format "a dial to a silent in-process acceptor ended with ~a, not its handshake timeout"
                (if (exn? outcome) (exn-message outcome) outcome)))
(thread-wait acceptor)
(when outcome (thread-wait dialer))
(inproc-netlayer-release! nl)
(printf "racket test OK: a silent acceptor's dial ends at its handshake deadline\n")
