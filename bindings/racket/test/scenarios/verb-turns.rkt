#lang racket/base
;; Almost every library verb resumes queued Host work before it returns, so a call
;; to one actor can run inside a verb that names another, or none. Such a turn is
;; like any other: it is refused a wait, what it tells and sends goes out, and its
;; failure is reported.

(require "../../glowcap.rkt"
         (only-in "../../private/abi-value.rkt" ref->c)
         (only-in "../../private/action.rkt" drain-host-actions!)
         "../../private/constants.rkt"
         (only-in "../../private/drain-effects.rkt" with-host-drain)
         (only-in "../../private/errors.rkt" check/host)
         "../../private/ffi-host.rkt"
         (only-in "../../private/ffi-shared.rkt" pin-immobile)
         (only-in "../../private/host.rkt" make-fresh-host)
         (only-in "../../private/host/state.rkt" host-progress-evt host-ptr monotonic-ms)
         (only-in "../../private/promise.rkt" session-vow-id)
         (only-in "../../private/session/state.rkt" session-ptr)
         (only-in "../../private/turn.rkt" call-waiting park)
         (only-in "../../private/vat.rkt" vat-resolve-target)
         "support.rkt")

(define (refused-in-turn? thunk)
  (with-handlers ([exn:fail:glowcap?
                   (lambda (e) (regexp-match? #rx"cannot wait inside its turn" (exn-message e)))])
    (thunk)
    #f))

(define (queue-tell! m actor)
  (check/host (glowcap_host_tell (host-ptr m) (ref->c actor) #f 0 #f 0)))

(define (messages-of events) (map failure-event-primary-message events))

(define partner-host #f)
(with-socket-pair
  #:sink (lambda (exporter) (set! partner-host exporter) (lambda _ "answer"))
  (lambda (dialed m sink _partner _out)
    (define host (host-ptr m))
    (define session (session-ptr dialed))
    (host-publish partner-host "other" void)
    (define other (within 5 "the second fetch" (lambda () (session-fetch dialed "other"))))
    (define pipelined (session-send-promise dialed sink 'ask))

    (define refusals '())
    (define heard 0)
    (define asked #f)
    (define ran 0)
    (define echo (host-spawn m (lambda _ (set! heard (add1 heard)) #t)))
    (define working
      (host-spawn m
                  (lambda _
                    (set! refusals
                          (list (refused-in-turn? (lambda () (park 'here (make-semaphore 0))))
                                (refused-in-turn? (lambda () (call-waiting 'here void)))))
                    (host-tell m echo 'note)
                    (set! asked (session-send-promise dialed sink 'ask))
                    (set! ran (add1 ran))
                    #t)))
    (define raising (host-spawn m (lambda _ (set! ran (add1 ran)) (error "its own words"))))
    ;; A reply that cannot be encoded is a failure of the binding, not of the
    ;; behavior, and the callback latches it.
    (define unencodable (host-spawn m (lambda _ (set! ran (add1 ran)) car)))

    ;; Run `verb` with a call to each actor queued ahead of it, and check that the
    ;; verb itself ran all three.
    (define (check-verb! name verb)
      (set! ran 0)
      (set! heard 0)
      (void (take-runtime-failures!) (host-take-failures! m))
      (with-host-drain m
        (lambda ()
          (for ([actor (in-list (list working raising unencodable))]) (queue-tell! m actor))
          (define before ran)
          (define rc (call-with-values verb (lambda (rc . _) rc)))
          (define inside (- ran before))
          (expect (= rc OK) (format "~a answered ~a" name rc))
          (expect (= inside 3) (format "~a ran ~a of 3 queued calls" name inside))
          (drain-host-actions! m)))
      (expect (equal? refusals '(#t #t)) (format "a wait under ~a was not refused" name))
      (expect (= heard 1) (format "a tell under ~a was heard ~a times" name heard))
      (define answer (within 5 "the answer" (lambda () (session-await dialed asked))))
      (expect (equal? answer "answer") (format "a send under ~a answered ~s" name answer))
      (define told
        (filter (lambda (message) (regexp-match? #rx"its own words" message))
                (messages-of (host-take-failures! m))))
      (expect (= (length told) 1)
              (format "an error under ~a was recorded ~a times" name (length told)))
      (define latched (take-runtime-failures!))
      (expect (and (= (length latched) 1)
                   (equal? (failure-event-operation (car latched)) "host.behavior")
                   (regexp-match? #rx"unsupported argument" (car (messages-of latched))))
              (format "a binding failure under ~a was recorded as ~s" name (messages-of latched))))

    (for ([row
           (in-list
            (list
             (cons "session_fetch"
                   (lambda () (glowcap_host_session_fetch session (pin-immobile #"sink") 4)))
             (cons "session_send"
                   (lambda () (glowcap_host_session_send session (ref->c sink) #f 0 #f 0)))
             (cons "session_tell"
                   (lambda () (glowcap_host_session_tell session (ref->c sink) #f 0 #f 0)))
             (cons "session_listen"
                   (lambda () (glowcap_host_session_listen session (ref->c sink))))
             (cons "host_send" (lambda () (glowcap_host_send host (ref->c sink) #f 0 #f 0)))
             (cons "host_tell" (lambda () (glowcap_host_tell host (ref->c sink) #f 0 #f 0)))
             (cons "vow_send"
                   (lambda ()
                     (glowcap_host_vow_send host (session-vow-id pipelined) #f 0 #f 0)))
             (cons "vow_tell"
                   (lambda ()
                     (glowcap_host_vow_tell host (session-vow-id pipelined) #f 0 #f 0)))
             (cons "vow_index"
                   (lambda () (glowcap_host_vow_index host (session-vow-id pipelined) 0)))
             (cons "ref_release" (lambda () (glowcap_host_ref_release host (ref->c other) 1)))
             (cons "session_close_progress"
                   (lambda () (glowcap_host_session_close_progress session (monotonic-ms))))
             (cons "session_open_accepted"
                   (lambda ()
                     (glowcap_host_session_open_accepted
                      host (pin-immobile #"tcp") 3 DESIGNATOR-SCHEME-ADDRESS
                      (pin-immobile #"127.0.0.1:9") 11 (pin-immobile #"") 0)))
             (cons "session_break_far_vows"
                   (lambda ()
                     (glowcap_host_session_break_far_vows session (pin-immobile #"over") 4)))))])
      (check-verb! (car row) (cdr row)))

    ;; A pass that stays silent when idle still wakes the Host's waiters for a
    ;; behavior its verb ran.
    (define quiet (host-spawn m void))
    (define progress #f)
    (with-host-drain m #:idle-silent? #t
      (lambda ()
        (queue-tell! m quiet)
        (set! progress (host-progress-evt m))
        (define-values (rc _state) (glowcap_host_session_close_progress session (monotonic-ms)))
        (check/host rc)
        (drain-host-actions! m)))
    (expect (sync/timeout 0 progress) "a behavior run by a close check wakes nobody")

    ;; A behavior of another Host calls this one twice, and the second call runs
    ;; what the first queued.
    (define elsewhere (make-fresh-host))
    (define inside #f)
    (define caller
      (host-spawn elsewhere
                  (lambda _
                    (host-tell m working 'go)
                    (host-tell m sink 'note)
                    (set! inside ran)
                    #t)))
    (set! ran 0)
    (void (within 5 "the calling turn" (lambda () (host-send elsewhere caller 'go))))
    (expect (equal? inside 1) (format "the second call ran ~a queued calls" inside))
    (expect (equal? refusals '(#t #t)) "a wait inside two turns was not refused")
    (for ([closing (in-list (list elsewhere m))])
      (void (within 5 "the Host close" (lambda () (host-close! closing)))))))
(printf "racket test OK: a behavior run by any library verb runs in a turn\n")

;; Section: a told behavior that raises leaves exactly one record, whichever tell
;; reached it. The Host records the turns it runs, and the binding records those of
;; the session's own vat, which the Host never sees.
(with-socket-pair
  #:sink (lambda (exporter) (set! partner-host exporter) (lambda _ (error "told: wire")))
  (lambda (dialed m sink _partner _out)
    (define (records host)
      (messages-of (append (host-take-failures! host) (take-runtime-failures!))))
    (define (check-told! name host tell!)
      (void (records host))
      (tell!)
      (sync-idle!)
      (define kept (records host))
      (expect (equal? kept (list (format "told: ~a" name)))
              (format "a failed tell (~a) left ~s" name kept)))
    (define (failing name) (lambda _ (error (format "told: ~a" name))))
    (define hosted (host-spawn m (failing "hosted")))
    (define nested (host-spawn m (failing "nested")))
    (define teller (host-spawn m (lambda _ (host-tell m nested 'go) #t)))
    (define local (session-spawn dialed (lambda (_bcom) (failing "local"))))
    (define behind (session-spawn dialed (lambda (_bcom) (failing "proxy"))))
    (define proxy (session-caretaker dialed behind))
    (define vat-only (session-spawn dialed (lambda (_bcom) (failing "vat"))))
    (define vat (session-vat dialed))
    (check-told! "hosted" m (lambda () (host-tell m hosted 'go)))
    (check-told! "nested" m (lambda () (void (host-send m teller 'go))))
    (check-told! "wire" partner-host (lambda () (session-tell dialed sink 'go)))
    (check-told! "local" m (lambda () (session-tell dialed local 'go)))
    (check-told! "proxy" m (lambda () (session-tell dialed proxy 'go)))
    (check-told! "vat" m
                 (lambda ()
                   (with-vat vat (<-np (vat-resolve-target vat vat-only) 'go))
                   (drive vat)))
    (void (within 5 "the Host close" (lambda () (host-close! m))))))
(printf "racket test OK: a failed tell is recorded once\n")
