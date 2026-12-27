#lang racket/base
;; A thread killed inside a frame call leaves the C call running. The call keeps
;; what it borrows, frees what it produced, and gives up its lane when it
;; returns, so the connection still reads, writes and releases. A thread killed in
;; an accept, or in a TCP call on the place's own thread, leaves nothing held. A
;; thread killed while it holds the Host lock, runs a drain's listeners, or ends a
;; session leaves work another thread finishes.

(require ffi/unsafe
         ffi/unsafe/os-thread
         racket/runtime-path
         "../../glowcap-inproc.rkt"
         "../../glowcap-onion.rkt"
         "../../glowcap-tcp.rkt"
         (only-in "../../private/async.rkt"
                  async-transport async-transport-write-frame! async-transport-flush!
                  async-transport-read-some! async-transport-close!)
         (only-in "../../private/constants.rkt" OK)
         (only-in "../../private/host.rkt" make-fresh-host host-close!)
         (only-in "../../private/host/actors.rkt" host-spawn host-send-promise)
         (only-in "../../private/host/state.rkt" call-with-host)
         (only-in "../../private/off-place.rkt" make-lane call-when-idle call/off-place)
         (only-in "../../private/promise.rkt" session-vow-listen! session-vow-state)
         (only-in "../../private/pump.rkt" host-wait-until)
         "../../private/session.rkt"
         (only-in "../../private/session/transport-end.rkt" close-session-transport!)
         (only-in "../../private/session/state.rkt" session-released?
                  session-read-ended?)
         (except-in "support.rkt" within))

;; Run `thunk` on its own thread and return its value, or fail once it outlasts
;; five seconds.
(define (within what thunk)
  (define result (make-channel))
  (void (thread (lambda () (channel-put result (with-handlers ([exn:fail? values]) (thunk))))))
  (define outcome (sync/timeout 5 (wrap-evt result list)))
  (unless outcome (fail (format "~a did not finish" what)))
  (when (exn? (car outcome)) (fail (format "~a raised ~a" what (exn-message (car outcome)))))
  (car outcome))

;; Park `thunk` on a thread and end that thread the way `end!` does. An idle place says
;; that the thread has made its call, and the short wait lets a call that returns at
;; once say so.
(define (park-and-end what end! thunk)
  (define owner (make-custodian))
  (define parked (parameterize ([current-custodian owner]) (thread thunk)))
  (expect (sync/timeout 5 (system-idle-evt)) (format "~a: the place never turned idle" what))
  (expect (not (sync/timeout 0.05 parked)) (format "~a: the call did not park" what))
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

;; A TCP read parks only its own thread. Ending that thread leaves the read in C,
;; which consumes the first frame, and both releases wait for it.
(when (os-thread-enabled?)
  (for ([end (in-list ends)])
    (define what (format "tcp after ~a" (car end)))
    (define nl (make-netlayer))
    (define lst (netlayer-listen nl "127.0.0.1" 0))
    (define client (netlayer-connect nl "127.0.0.1" (listener-port lst)))
    (define server (listener-accept lst))
    (park-and-end what (cdr end) (lambda () (connection-read-frame server)))
    (connection-write-frame! client #"first")
    (connection-write-frame! client #"second")
    (expect (equal? #"second" (within what (lambda () (connection-read-frame server))))
            (format "~a: the next read did not answer the next frame" what))
    (park-and-end what (cdr end) (lambda () (connection-read-frame server)))
    (within (format "~a: the connection release" what) (lambda () (connection-release! server)))
    (expect (eof-object? (within what (lambda () (connection-read-frame client))))
            (format "~a: the partner's read did not answer the end of stream" what))
    (define other (netlayer-connect nl "127.0.0.1" (listener-port lst)))
    (park-and-end what (cdr end) (lambda () (connection-read-frame other)))
    (within (format "~a: the netlayer release" what) (lambda () (netlayer-release! nl)))))
(printf "racket test OK: a parked TCP read stops only its own thread and ends with a release\n")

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
;; scheduler can switch away right around it. Each round kills a thread that has just
;; been switched away from while it did nothing but such calls, and both connections
;; still release.
(let ()
  (define nl (make-netlayer))
  (define lst (netlayer-listen nl "127.0.0.1" 0))
  (for ([_ (in-range 20)])
    (define client (netlayer-connect nl "127.0.0.1" (listener-port lst)))
    (define server (listener-accept lst))
    (define rounds 0)
    (define busy
      (thread
       (lambda ()
         (let loop ()
           (connection-write-frame! client #"x")
           (connection-read-frame server)
           (set! rounds (add1 rounds))
           (loop)))))
    (within "the first TCP round" (lambda () (let wait () (when (zero? rounds) (sleep 0) (wait)))))
    (expect (not (thread-dead? busy)) "the TCP caller ended before its kill")
    (kill-thread busy)
    (within "the TCP releases after a kill"
            (lambda ()
              (connection-release! client)
              (connection-release! server))))
  (netlayer-release! nl))
(printf "racket test OK: a killed TCP caller leaves its connection releasable\n")
;; Hold `m`'s lock on a thread until `let-go` is posted. Returns the thread.
(define (hold-host-lock m let-go)
  (define held (make-semaphore 0))
  (define holder
    (thread
     (lambda ()
       (call-with-host m (lambda () (semaphore-post held) (semaphore-wait let-go))))))
  (expect (sync/timeout 5 held) "the Host lock was never held")
  holder)

;; Section: a killed holder of the Host lock releases it, both to a thread
;; already waiting and to every later caller, the Host close included.
(let ()
  (define m (make-fresh-host))
  (define holder (hold-host-lock m (make-semaphore 0)))
  (define waiting (thread (lambda () (call-with-host m void))))
  (sync-idle!)
  (expect (not (sync/timeout 0 waiting)) "a second thread entered a held Host")
  (kill-thread holder)
  (expect (sync/timeout 5 waiting) "a thread waiting for a killed holder never entered the Host")
  (within "the Host close after a killed lock holder" (lambda () (host-close! m))))
(printf "racket test OK: a killed holder of the Host lock releases it\n")

;; Section: one settle fires two listeners, and the thread firing them is
;; killed inside the first. A thread waiting on the Host runs the second exactly
;; once, and the killed listener does not start again.
(let ()
  (define m (make-fresh-host))
  (define parked #f)
  (define parker
    (host-spawn m (lambda (_method . _args) (set! parked (host-defer-turn m)) (void))))
  (define v (host-send-promise m parker 'park))
  (define heard '())
  (define firing (make-channel))
  (session-vow-listen!
   v (lambda (_value _broken?)
       (set! heard (cons 'first heard))
       (channel-put firing (current-thread))
       (sync never-evt)))
  (session-vow-listen! v (lambda (_value _broken?) (set! heard (cons 'second heard))))
  (define (await-second)
    (host-wait-until m (lambda () (and (memq 'second heard) #t)) 'killed-callers))
  (define waiting (thread await-second))
  (sync-idle!)
  (expect (not (sync/timeout 0 waiting)) "a listener fired before its vow settled")
  (void (thread (lambda () (resolver-fulfill! parked "late"))))
  (define firer (sync/timeout 5 firing))
  (expect firer "the settle fired no listener")
  ;; The parked waiter must wake by itself, unless it was the one firing.
  (kill-thread firer)
  (define survivor (if (eq? firer waiting) (thread await-second) waiting))
  (expect (sync/timeout 5 survivor) "the listener behind a killed one never ran")
  (within "the Host close after a killed drain" (lambda () (host-close! m)))
  (expect (equal? heard '(second first))
          (format "the listeners fired as ~s" (reverse heard))))
(printf "racket test OK: a killed drain leaves its unrun listeners to the next one\n")

;; Section: the thread that reads end of stream is ended while it waits for the
;; Host lock to end the session. The session is still released and its far vow
;; still breaks. A break waits until the reader has done that itself, and a killed
;; reader leaves it to the next thread that waits on the session.
(for ([end! (in-list (list kill-thread break-thread))]
      [what (in-list '("killed" "broken"))])
  (define cut? #f)
  (define at-end (make-semaphore 0))
  (define deliver-end (make-semaphore 0))
  (with-socket-pair
    #:wrap
    (lambda (inner)
      (async-transport
       (async-transport-write-frame! inner)
       (async-transport-flush! inner)
       (lambda (wake)
         (cond
           [cut? (semaphore-post at-end) (semaphore-wait deliver-end) eof]
           [else ((async-transport-read-some! inner) wake)]))
       (async-transport-close! inner)))
    (lambda (dialed dialer sink partner _out)
      ;; The partner reads nothing more, so the far vow stays pending.
      (break-thread partner)
      (sync/timeout 5 partner)
      (define v (session-send-promise dialed sink 'keep))
      (set! cut? #t)
      (define reader
        (thread
         (lambda ()
           (with-handlers ([void void]) (session-await dialed v)))))
      (expect (sync/timeout 5 at-end) (format "a ~a reader never read" what))
      (define let-go (make-semaphore 0))
      (define holder (hold-host-lock dialer let-go))
      (semaphore-post deliver-end)
      (within "the end of the stream"
              (lambda ()
                (let loop ()
                  (unless (unbox (session-read-ended? dialed)) (sleep 0) (loop)))))
      ;; Every other thread is at rest, so the reader is waiting for the lock.
      (expect (sync/timeout 5 (system-idle-evt))
              (format "a ~a reader never waited for the Host lock" what))
      (end! reader)
      (semaphore-post let-go)
      (expect (sync/timeout 5 reader) (format "a ~a reader never ended" what))
      (sync/timeout 5 holder)
      (define outcome
        (within (format "a wait after a ~a reader" what)
                (lambda ()
                  (with-handlers ([exn:fail? exn-message]) (session-await dialed v) 'returned))))
      (expect (string? outcome) (format "a vow on a ~a reader's session answered" what))
      ;; The vow breaks just before the session is released.
      (within (format "the release after a ~a reader" what)
              (lambda ()
                (let loop () (unless (session-released? dialed) (sleep 0) (loop)))))
      (expect (pair? (session-vow-state v)) (format "a ~a reader left its far vow pending" what))
      (within "the Host close after an ended reader" (lambda () (host-close! dialer))))))
(printf "racket test OK: a reader ended at end of stream leaves its session to be released\n")

;; Section: a thread killed inside the transport's close leaves the close to the
;; next caller, so the channel still closes.
(let ()
  (define closes 0)
  (define closed 0)
  (define closing (make-semaphore 0))
  (with-socket-pair
    #:wrap
    (lambda (inner)
      (async-transport
       (async-transport-write-frame! inner)
       (async-transport-flush! inner)
       (async-transport-read-some! inner)
       (lambda ()
         (set! closes (add1 closes))
         (when (= closes 1) (semaphore-post closing) (sync never-evt))
         ((async-transport-close! inner))
         (set! closed (add1 closed)))))
    (lambda (dialed dialer _sink _partner _out)
      (define closer (thread (lambda () (close-session-transport! dialed))))
      (expect (sync/timeout 5 closing) "the transport's close never started")
      (kill-thread closer)
      (expect (sync/timeout 5 closer) "the closing thread outlived its kill")
      (within "the close after a killed closer" (lambda () (close-session-transport! dialed)))
      (expect (equal? (list closes closed) '(2 1))
              (format "the transport closes started and finished ~s times" (list closes closed)))
      (within "the Host close after a killed closer" (lambda () (host-close! dialer))))))
(printf "racket test OK: a killed closer leaves the transport's close to the next caller\n")
