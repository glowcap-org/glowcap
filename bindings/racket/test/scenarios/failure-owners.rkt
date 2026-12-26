#lang racket/base
;; Who hears of a failure. A session has one, which its serve and its close both raise. A
;; Host's close raises the failures of the sessions an application holds, and a dial the
;; Host made for itself is one record on its list.

(require racket/random
         "../../glowcap.rkt"
         "../../glowcap-tcp.rkt"
         "../../private/session.rkt"
         "../../private/host.rkt"
         "../../private/constants.rkt"
         "../../private/errors.rkt"
         (only-in "../../private/async.rkt"
                  async-transport async-transport-write-frame! async-transport-flush!
                  async-transport-read-some! async-transport-close! port-transport)
         (only-in "../../private/session/establish.rkt"
                  establish-accepted-session establish-dialed-locator-session)
         (only-in "../../private/session/state.rkt"
                  session-released? session-wire-failure)
         "support.rkt")

(define current-transport-close-ms
  (test-hook "session/transport-end.rkt" 'current-transport-close-ms))
(define library-dial-failed (test-hook "host.rkt" 'library-dial-failed))

(define (failed-with? outcome code)
  (and (exn:fail:glowcap? outcome) (= (exn:fail:glowcap-code outcome) code)))

;; Section: a session closes while its reader waits for room to feed the partner's next
;; call. The close is clean, so the serve is too, whether the session or its whole Host
;; is what closed.
(for ([close! (in-list (list (lambda (r) (session-close! (rig-accepted r)))
                             (lambda (r) (host-close! (rig-exporter r)))))]
      [what (in-list '("session" "Host"))])
  (define answered 0)
  (define r
    (open-rig #:high-water 4096
              (lambda (exporter)
                (host-publish exporter "bulk"
                              (lambda (_method . _args)
                                (set! answered (add1 answered))
                                (make-bytes 8192 7))))))
  (define c (rig-accepted r))
  (define bulk (fetch-while-serving (rig-dialed r) c "bulk"))
  (define writing (make-semaphore 0))
  (define writable (make-semaphore 0))
  (set-box! (rig-on-write r)
            (lambda () (semaphore-post writing) (sync (semaphore-peek-evt writable))))
  ;; Each read brings one call, so a later one meets a Host with no room.
  (define-values (serving served) (serve-accepted r))
  (define calls
    (for/list ([_ (in-range 4)])
      (begin0 (session-send-promise (rig-dialed r) bulk 'read) (sync-idle!))))
  (await "the parked write" writing)
  (expect (< answered 4) (format "no call was held for room: ~a of 4 ran" answered))
  (expect (eq? (unbox served) 'unfinished) "the serve of a full session returned early")
  (define closed (box 'unfinished))
  (define closing
    (thread (lambda () (set-box! closed (with-handlers ([exn? values]) (close! r))))))
  (sync-idle!)
  (semaphore-post writable)
  (await (format "the close of a ~a whose reader waits for room" what) closing)
  (await "the serve of a session closed while it waited for room" serving)
  (expect (void? (unbox closed)) (format "closing a full ~a is clean: ~s" what (unbox closed)))
  (expect (void? (unbox served))
          (format "a reader whose ~a closed while it waited for room is clean: ~s"
                  what (unbox served)))
  (expect (not (unbox (session-wire-failure c))) "a clean close left its session a failure")
  (expect (= (length calls) 4) "a call was collected early")
  (close-rig! r))
(printf "racket test OK: a close ends the wait of a reader that has no room\n")

;; One session between a driver loop's listener and a byte-fed Host. `use` receives the
;; loop's session, the call it waits on, the byte-fed session and its output port. The
;; byte-fed side has the call and never answers it.
(define (with-loop-session use)
  (define server (listen "127.0.0.1" 0))
  (define partner (make-host (crypto-random-bytes 32)))
  (define parked #f)
  (host-publish partner "silent" (lambda _ (set! parked (host-defer-turn partner)) (void)))
  (define-values (transport out) (dial-socket (server-port server)))
  (define dialed
    (establish-dialed-locator-session partner (tcp-locator "127.0.0.1" (server-port server))
                                      transport
                                      #:verified-channel-key #f
                                      #:handshake-timeout-ms 5000))
  (define c (accept server))
  (define reader
    (thread (lambda () (with-handlers ([exn:fail:glowcap? values]) (session-serve dialed)))))
  (define served (box 'unfinished))
  (define serving
    (thread
     (lambda () (set-box! served (with-handlers ([exn:fail? values]) (session-serve c))))))
  (define silent (within 5 "the fetch" (lambda () (session-fetch c "silent"))))
  (define call (session-send-promise c silent 'wait))
  (session-flush! c)
  (sync-idle!)
  (expect parked "the partner has the call")
  (use c out (lambda () (await "the serve of a loop's session" serving) (unbox served)))
  (completes 5 "the server close" (lambda () (server-close! server)))
  (completes 5 "the partner close" (lambda () (host-close! partner)))
  (expect (sync/timeout 5 reader) "the partner's serve returns")
  (expect (and silent call #t) "a call was collected early"))

;; Section: a loop's session closes with a grace that its unanswered call outlasts. That is
;; the session's one failure, whoever asks and however late.
(with-loop-session
 (lambda (c _out await-served)
   (define closed
     (within 5 "a close that outlasts its grace"
             (lambda () (session-close! c #:pending 'finish #:grace-ms 100))))
   (define served (await-served))
   (define again (within 5 "a second close" (lambda () (session-close! c))))
   (define waited (within 5 "the end of the session" (lambda () (session-wait-closed c))))
   (expect (failed-with? closed ERR-TIMEOUT)
           (format "a finish that outlasted its grace says so: ~s" closed))
   (for ([outcome (in-list (list served again waited))]
         [who (in-list '("serve" "second close" "later wait"))])
     (expect (eq? outcome closed)
             (format "the ~a names the grace the finish missed: ~s" who outcome)))))
(printf "racket test OK: a grace a loop's session missed is its one failure\n")

;; Section: the partner gives back an object it never held while a loop's session finishes.
;; The failure carries its exact cause although this side was already closing.
(with-loop-session
 (lambda (c out await-served)
   (define closed (box 'unfinished))
   (define closing
     (thread
      (lambda ()
        (set-box! closed (with-handlers ([exn:fail? values])
                           (session-close! c #:pending 'finish #:grace-ms #f))))))
   (sync-idle!)
   (write-bytes #"27:<13'op:gc-exports[99+][1+]>" out)
   (flush-output out)
   (await "the close of a session whose partner broke the protocol" closing)
   (define failure (unbox closed))
   (expect (and (failed-with? failure ERR-SESSION)
                (exn:fail:glowcap-abort failure)
                (equal? (abort-info-error-name (exn:fail:glowcap-abort failure)) "GcUnderflow"))
           (format "a failure met while closing names its cause: ~s" failure))
   (define served (await-served))
   (expect (eq? served failure) (format "the serve raises the same failure: ~s" served))))
(printf "racket test OK: a loop's session that fails while it closes names the cause\n")

;; A Host that dials an exporter for a capability it names, and the connector it dials
;; with. `on-close` runs when the dialed transport closes, and `opened` receives each
;; session the connector opened before it is returned. `use` receives the dialing Host, a
;; thunk that asks for the capability, and a thunk that returns the last session.
(define (with-dialing-host use #:on-close [on-close void] #:opened [opened void])
  (define exporter (make-host (crypto-random-bytes 32)))
  (define dialer (make-host (crypto-random-bytes 32)))
  (define-values (calls-in calls-out) (make-pipe))
  (define-values (replies-in replies-out) (make-pipe))
  (host-publish exporter "svc" void)
  (define accepting
    (thread
     (lambda ()
       (unfailing
         (session-serve
          (establish-accepted-session exporter "tcp" "127.0.0.1:9019"
                                      (port-transport calls-in replies-out)
                                      #:designator-scheme DESIGNATOR-SCHEME-ADDRESS
                                      #:verified-channel-key #f))))))
  (define dialed #f)
  (define ports (port-transport replies-in calls-out))
  (define connector
    (make-byte-connector
     (list TRANSPORT-TCP)
     (lambda (m loc timeout-ms _introducer pending)
       (set! dialed
             (establish-dialed-locator-session
              m loc
              (async-transport (async-transport-write-frame! ports)
                               (async-transport-flush! ports)
                               (async-transport-read-some! ports)
                               (lambda () (on-close) ((async-transport-close! ports))))
              #:verified-channel-key #f
              #:pending-dial pending
              #:handshake-timeout-ms timeout-ms))
       (opened dialed)
       dialed)))
  (use dialer
       (lambda ()
         (host-enliven dialer "ocapn://127.0.0.1%3A9019.tcp/s/c3Zj" #:connector connector))
       (lambda () dialed))
  (close-output-port calls-out)
  (completes 5 "closing the exporter" (lambda () (host-close! exporter)))
  (expect (sync/timeout 5 accepting) "the exporter's serve returns"))

;; Whether what a Host kept is one failed action.
(define (one-action? kept code)
  (and (= (length kept) 1)
       (equal? (failure-event-operation (car kept)) "host.action")
       (= (failure-event-primary-result (car kept)) code)))

;; Section: the transport of a session the Host dialed never finishes closing, and the
;; Host's own close is what ends it. The missed deadline is the dial's, on the Host's
;; list, and the Host closes cleanly.
(parameterize ([current-transport-close-ms 200])
  (define let-go (make-semaphore 0))
  (with-dialing-host
   #:on-close (lambda () (sync (semaphore-peek-evt let-go)))
   (lambda (m ask _dialed)
     (define fetched (within 5 "a capability from a session the Host dials" ask))
     (expect (ref? fetched) (format "the dial answers: ~s" fetched))
     (define closed (within 5 "closing a Host whose dial hangs" (lambda () (host-close! m))))
     (define kept (host-take-failures! m))
     (semaphore-post let-go)
     (expect (void? closed) (format "a dial that hangs does not fail its Host: ~s" closed))
     (expect (one-action? kept ERR-TIMEOUT)
             (format "a dial that hangs is one record of its Host: ~s" kept)))))
(printf "racket test OK: a session the Host dialed fails on its list and not its close\n")

;; Section: a break lands after the session of a dial is open and before the connector
;; returns it. The dial still owns that session, so it closes with no Host close.
;; The break then ends the dial's own thread, whose handler is told of it.
(define interrupted '())
(parameterize ([uncaught-exception-handler
                (lambda (raised)
                  (set! interrupted (cons raised interrupted))
                  ((error-escape-handler)))])
  (with-dialing-host
   #:opened (lambda (_c) (break-thread (current-thread)) (sleep 5))
   (lambda (m ask dialed)
     (define answer (within 5 "a capability whose dial was interrupted" ask))
     (expect (glowcap-exporter-unreachable? answer)
             (format "a dial that was interrupted says so: ~s" answer))
     (sync-idle!)
     (expect (session-released? (dialed)) "an interrupted dial left its session open")
     (define kept (host-take-failures! m))
     (expect (null? kept) (format "an interrupted dial fails nothing else: ~s" kept))
     (define closed (within 5 "closing the dialing Host" (lambda () (host-close! m))))
     (expect (void? closed) (format "the Host closes cleanly: ~s" closed)))))
(expect (and (= (length interrupted) 1) (exn:break? (car interrupted)))
        (format "only the break ends the dial's thread: ~s" interrupted))
(printf "racket test OK: a dial interrupted before its connector returned leaves no session\n")

;; Section: the library refuses the report of a failed dial for good. That is one record of
;; the dial, and the Host closes cleanly.
(let ()
  (define m (make-host (crypto-random-bytes 32)))
  (define report (unbox library-dial-failed))
  (define reported (make-semaphore 0))
  (define refusing
    (make-byte-connector (list TRANSPORT-TCP) (lambda _arguments (error "no route"))))
  (set-box! library-dial-failed
            (lambda _arguments (semaphore-post reported) ERR-INVALID-ARGUMENT))
  (define heard #f)
  (define asking
    (thread
     (lambda ()
       (set! heard
             (with-handlers ([exn:fail? values])
               (host-enliven m "ocapn://127.0.0.1%3A1.tcp/s/c3Zj" #:connector refusing))))))
  (await "the dial's report" reported)
  (sync-idle!)
  (set-box! library-dial-failed report)
  (define kept (host-take-failures! m))
  (expect (one-action? kept ERR-INVALID-ARGUMENT)
          (format "a refused dial report is one record: ~s" kept))
  (define closed (within 5 "closing the Host" (lambda () (host-close! m))))
  (expect (void? closed) (format "a refused dial report does not fail its Host: ~s" closed))
  (await "the end of the call the dial was for" asking)
  (expect (exn:fail:glowcap? heard) (format "the close ends the waiting call: ~s" heard)))
(printf "racket test OK: a dial report refused for good is one record\n")
