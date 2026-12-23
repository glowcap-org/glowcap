#lang racket/base
;; A thread killed inside a frame call leaves the C call running. The call keeps
;; what it borrows, frees what it produced, and gives up its lane when it
;; returns, so the connection still reads, writes and releases. A thread killed in
;; an accept, or in a TCP call on the place's own thread, leaves nothing held.

(require ffi/unsafe
         ffi/unsafe/os-thread
         racket/runtime-path
         "../../glowcap-inproc.rkt"
         "../../glowcap-onion.rkt"
         "../../glowcap-tcp.rkt"
         (only-in "../../private/constants.rkt" OK)
         (only-in "../../private/off-place.rkt" make-lane call-when-idle call/off-place)
         "support.rkt")

;; Run `thunk` on its own thread and return its value, or fail once it outlasts
;; five seconds.
(define (within what thunk)
  (define result (make-channel))
  (void (thread (lambda () (channel-put result (with-handlers ([exn:fail? values]) (thunk))))))
  (define outcome (sync/timeout 5 (wrap-evt result list)))
  (unless outcome (fail (format "~a did not finish" what)))
  (when (exn? (car outcome)) (fail (format "~a raised ~a" what (exn-message (car outcome)))))
  (car outcome))

;; Park `thunk` on a thread and end that thread the way `end!` does.
(define (park-and-end what end! thunk)
  (define owner (make-custodian))
  (define parked (parameterize ([current-custodian owner]) (thread thunk)))
  (expect (not (sync/timeout 0.2 parked)) (format "~a: the call did not park" what))
  (end! parked owner)
  (expect (sync/timeout 5 parked) (format "~a: the thread outlived its end" what)))

(define ends
  (list (cons "kill-thread" (lambda (parked _owner) (kill-thread parked)))
        (cons "custodian-shutdown-all" (lambda (_parked owner) (custodian-shutdown-all owner)))))

(when (os-thread-enabled?)
  (for ([end (in-list ends)] [i (in-naturals)])
    (define what (format "inproc after ~a" (car end)))
    (define nl (make-inproc-netlayer))
    (define designator (format "killed-reader-~a" i))
    (define lst (inproc-netlayer-listen nl designator))
    (define client (inproc-netlayer-connect nl designator))
    (define server (inproc-listener-accept lst))
    (define (park-reader!)
      (park-and-end what (cdr end) (lambda () (inproc-connection-read-frame server))))

    ;; The ended reader's call consumes the first frame, and the next read
    ;; answers the second.
    (park-reader!)
    (inproc-connection-write-frame! client #"first")
    (inproc-connection-write-frame! client #"second")
    (expect (equal? #"second" (within what (lambda () (inproc-connection-read-frame server))))
            (format "~a: the next read did not answer the next frame" what))

    ;; Both releases find a call still in C. The first is the connection's own,
    ;; and the second reaches the connection through its netlayer.
    (park-reader!)
    (within (format "~a: the connection release" what)
            (lambda () (inproc-connection-release! server)))
    (define other (inproc-netlayer-connect nl designator))
    (park-and-end what (cdr end) (lambda () (inproc-connection-read-frame other)))
    (within (format "~a: the netlayer release" what) (lambda () (inproc-netlayer-release! nl)))
    (inproc-connection-release! client)
    (inproc-listener-release! lst)))
(printf "racket test OK: a killed reader leaves its connection usable and releasable\n")

;; The daemon answers the dial and then reads one short prefix, so a large write
;; parks. It runs as a child because the dial stops every thread in this place.
(define-runtime-path fake-tor-path "../fake-tor.rkt")
(when (os-thread-enabled?)
  (define racket-exe (find-executable-path (find-system-path 'exec-file)))
  (define-values (daemon records daemon-in _err)
    (subprocess #f #f (current-error-port) racket-exe "-y" (path->string fake-tor-path)))
  (close-output-port daemon-in)
  (void (plumber-add-flush! (current-plumber) (lambda (_handle) (subprocess-kill daemon #t))))
  (define socks
    (within "the fake Tor start"
            (lambda ()
              (let loop ()
                (define line (read-line records 'any))
                (when (eof-object? line) (error "the fake Tor daemon ended"))
                (cond [(regexp-match #rx"^socks (.*)$" line) => cadr]
                      [else (loop)])))))
  (define frame-bytes (* 16 1024 1024))
  (define nl (make-onion-netlayer #:socks socks))
  (define cn
    (onion-netlayer-connect
     nl "wy46gxdweyqn5m7ntzwlxinhdia2jjanlsh37gxklwhfec7yxqr4k3qd" 'syrup (* 2 frame-bytes)))
  (park-and-end "onion write" (cdar ends)
                (lambda () (onion-connection-write-frame! cn (make-bytes frame-bytes 7))))
  (park-and-end "onion read" (cdar ends) (lambda () (onion-connection-read-frame cn)))
  (within "the onion release after both callers were killed"
          (lambda () (onion-connection-release! cn)))
  (within "the onion netlayer release" (lambda () (onion-netlayer-release! nl)))
  (subprocess-kill daemon #t)
  (close-input-port records))
(printf "racket test OK: a killed onion reader and writer leave the connection releasable\n")

;; A call held open by an OS semaphore, with its caller killed. Only the call can
;; reach the buffer it borrows, and that buffer survives collection until the call
;; returns. The call then finishes its result and turns the lane idle.
(when (os-thread-enabled?)
  (define lane (make-lane))
  (define entered (make-os-semaphore))
  (define proceed (make-os-semaphore))
  (define finished (box #f))
  (define borrowed (make-weak-box #f))
  (define (raw _handle _arg _text _cap _text-len)
    (os-semaphore-post entered)
    (os-semaphore-wait proceed)
    OK)
  (park-and-end
   "borrowed buffer" (cdar ends)
   (lambda ()
     (define payload (malloc 64 'atomic-interior))
     (set! borrowed (make-weak-box payload))
     (call/off-place lane (lambda () 'handle) raw #f
                     #:borrowed payload
                     #:finish (lambda (rc) (set-box! finished rc)))))
  (os-semaphore-wait entered)
  (for ([_ (in-range 3)]) (collect-garbage))
  (expect (weak-box-value borrowed) "borrowed buffer: collected while the call still used it")
  (define freed (thread (lambda () (call-when-idle (list lane) void))))
  (expect (not (sync/timeout 0.1 freed)) "borrowed buffer: the lane turned idle during the call")
  (os-semaphore-post proceed)
  (expect (sync/timeout 5 freed) "borrowed buffer: the lane stayed held after the call")
  (expect (equal? (unbox finished) OK) "borrowed buffer: the call did not finish its result"))
(printf "racket test OK: a running call keeps what it borrows after its caller is killed\n")

;; A killed accepter leaves its listener accepting, wakes no sibling wrongly, and
;; costs no connection. One arrival answers one of two parked accepters, and the
;; other goes back to waiting without stopping the place.
(define (check-killed-accepter what nl listen dial accept release-listener! release-nl!)
  (define lst (listen))
  (define (park-accepter!)
    (park-and-end what (cdar ends) (lambda () (accept lst))))
  (park-accepter!)
  (define accepted (make-channel))
  (define siblings
    (for/list ([_ (in-range 2)])
      (thread (lambda ()
                (channel-put accepted (with-handlers ([exn:fail? values]) (accept lst)))))))
  (expect (not (sync/timeout 0.05 accepted)) (format "~a: an accept did not park" what))
  (for ([_ (in-range 2)])
    (dial lst)
    (define outcome (sync/timeout 5 accepted))
    (expect outcome (format "~a: an arrival reached no parked accept" what))
    (expect (not (exn? outcome)) (format "~a: an accept ended as ~s" what outcome))
    (expect (not (sync/timeout 0.05 accepted)) (format "~a: one arrival ended two accepts" what)))
  (for-each thread-wait siblings)
  (park-accepter!)
  (within (format "~a: the listener release" what) (lambda () (release-listener! lst)))
  (define other (listen))
  (park-and-end what (cdar ends) (lambda () (accept other)))
  (within (format "~a: the netlayer release" what) (lambda () (release-nl! nl))))

(let ([nl (make-netlayer)])
  (check-killed-accepter
   "TCP accept" nl
   (lambda () (netlayer-listen nl "127.0.0.1" 0))
   (lambda (lst) (netlayer-connect nl "127.0.0.1" (listener-port lst)))
   listener-accept listener-release! netlayer-release!))
(let ([nl (make-inproc-netlayer)])
  (check-killed-accepter
   "inproc accept" nl
   (lambda () (inproc-netlayer-listen nl "killed-accepter"))
   (lambda (_lst) (inproc-netlayer-connect nl "killed-accepter"))
   inproc-listener-accept inproc-listener-release! inproc-netlayer-release!))
(printf "racket test OK: a killed accepter leaves its listener usable and releasable\n")

;; A frame call on the place's own thread cannot be killed while C runs, but the
;; scheduler can switch away right around it. Each round kills a thread at such a
;; switch, and both connections still release.
(let ()
  (define nl (make-netlayer))
  (define lst (netlayer-listen nl "127.0.0.1" 0))
  (for ([_ (in-range 20)])
    (define client (netlayer-connect nl "127.0.0.1" (listener-port lst)))
    (define server (listener-accept lst))
    (define busy
      (thread
       (lambda ()
         (let loop ()
           (connection-write-frame! client #"x")
           (connection-read-frame server)
           (loop)))))
    (for ([_ (in-range 3)]) (sleep 0))
    (kill-thread busy)
    (within "the TCP releases after a kill"
            (lambda ()
              (connection-release! client)
              (connection-release! server))))
  (netlayer-release! nl))
(printf "racket test OK: a killed TCP caller leaves its connection releasable\n")
