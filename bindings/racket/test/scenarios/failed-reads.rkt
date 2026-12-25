#lang racket/base
;; A transport whose reads fail while the session or its Host is closing. The failure
;; is a finishing close's own when output is lost with it, and costs nothing otherwise.
;; The reader never reads on, and no close waits for the deadline because of it.

(require (only-in ffi/unsafe ptr-equal?)
         racket/random
         "../../glowcap.rkt"
         "../../private/session.rkt"
         "../../private/host.rkt"
         (only-in "../../private/host/state.rkt" host-bump-progress!)
         "../../private/constants.rkt"
         "../../private/errors.rkt"
         (only-in "../../private/async.rkt" async-connection-tail-resumed? async-transport
                  async-transport-read-some! async-transport-write-frame! port-transport)
         (only-in "../../private/promise.rkt" session-vow-state)
         (only-in "../../private/session/outbound.rkt" outbound-close-delivered?)
         (only-in "../../private/session/state.rkt" session-async session-outbound session-ptr
                  session-released?)
         "support.rkt")

(define current-memory-retry-ms (test-hook "action.rkt" 'current-memory-retry-ms))
(define current-transport-close-ms
  (test-hook "session/transport-end.rkt" 'current-transport-close-ms))
(define host-feed-bytes (test-hook "pump.rkt" 'host-feed-bytes))
(define host-resume-feed (test-hook "pump.rkt" 'host-resume-feed))

(define read-error (make-glowcap-error ERR-IO "the read failed"))
(define (close-to-finish! c) (session-close! c #:pending 'finish #:grace-ms #f))

;; A collected reference queues a frame of its own, which a case that counts frames
;; would see. Every reference a case makes stays here.
(define held '())
(define (hold! . references) (set! held (append references held)))

;; Close the accepting side of `r` with `close!` once its reads fail, and return what
;; the close and the serve ended with. `after-first` says what a read after the failed
;; one does. Reads fail from the moment `due?` holds, and `on-failure` runs with the
;; first one.
(define (close-with-failed-read r close! #:after-first [after-first 'raise]
                                #:when [due? (lambda () #t)] #:on-failure [on-failure void])
  (define c (rig-accepted r))
  (define failed-reads 0)
  (define closing? #f)
  (define-values (serving served) (serve-accepted r))
  (sync-idle!)
  (set-box! (rig-on-read r)
            (lambda ()
              (when (and closing? (due?))
                (set! failed-reads (add1 failed-reads))
                (on-failure)
                (cond
                  [(or (= failed-reads 1) (eq? after-first 'raise)) (raise read-error)]
                  [else ((rig-end-stream! r))]))))
  (define closed (within 3 "a close whose reads fail" (lambda () (set! closing? #t) (close!))))
  (expect (sync/timeout 3 serving) "the serve of a closing session returns")
  (expect (session-released? c) "a failed read releases the closing session")
  (expect (= failed-reads 1) (format "nothing reads on after a failed read: ~a reads" failed-reads))
  (expect (= (unbox (rig-closes r)) 1) "the transport closes once")
  (values closed (unbox served)))

;; A rig whose accepting side waits for an answer that never comes, so a finishing
;; close stays open. Returns the call too.
(define (open-waiting-rig)
  (define r (open-rig (lambda (exporter) (host-publish exporter "echo" (lambda (_method) "reply")))))
  (void (fetch-while-serving (rig-dialed r) (rig-accepted r) "echo"))
  (define silent (fetch-while-serving (rig-accepted r) (rig-dialed r) "silent"))
  (define call (session-send-promise (rig-accepted r) silent 'wait))
  (session-flush! (rig-accepted r))
  (hold! silent call)
  (values r silent call))

;; Park the writer inside the first of `count` notes, and leave the rest in the Host.
;; `parked` is the wait, and what it raises fails the write.
(define (park-notes! r silent count #:parked [parked park-until-closed])
  (define writing (make-semaphore 0))
  (set-box! (rig-on-write r) (lambda () (semaphore-post writing) (parked r)))
  ;; Each caller ends the session its own way and asserts that failure, which every note
  ;; still waiting raises too.
  (define (tell!)
    (void
     (thread
      (lambda ()
        (with-handlers ([exn:fail? void]) (session-tell (rig-accepted r) silent 'note))))))
  (tell!)
  (await "the parked write" writing)
  (for ([_ (in-range (sub1 count))]) (tell!))
  (sync-idle!))

;; Section: a read fails while frames wait to be written. The read's error is what the
;; close raises, whatever a later read would answer. The discarded output is its one
;; consequence, whether the library still held a frame or the writer had taken it.
(for* ([after-first (in-list '(raise end))]
       [notes (in-list '(1 2))])
  (define-values (r silent _call) (open-waiting-rig))
  (park-notes! r silent notes)
  (define-values (closed served)
    (close-with-failed-read r (lambda () (close-to-finish! (rig-accepted r)))
                            #:after-first after-first))
  (define (read-error? outcome)
    (and (discard-kept? outcome ERR-IO "QueuedOutputDiscarded")
         (regexp-match? #rx"the read failed" (exn-message outcome))))
  (expect (read-error? closed)
          (format "a close that loses ~a frames raises: ~s" notes closed))
  (expect (read-error? served) (format "its serve raises the same: ~s" served))
  (close-rig! r))
(printf "racket test OK: a read that fails over unwritten output fails its close\n")

;; Section: the library has already delivered its CLOSE when the read fails, and the
;; writer is parked. The close raises the read's error and does not wait for the
;; deadline.
(let ()
  (define r (open-rig void))
  (define silent (fetch-while-serving (rig-accepted r) (rig-dialed r) "silent"))
  (hold! silent)
  (park-notes! r silent 1)
  (define-values (closed _served)
    (close-with-failed-read r (lambda () (close-to-finish! (rig-accepted r)))))
  (expect (and (exn:fail:glowcap? closed)
               (= (exn:fail:glowcap-code closed) ERR-IO)
               (regexp-match? #rx"the read failed" (exn-message closed)))
          (format "a delivered CLOSE raises the failed read: ~s" closed))
  (close-rig! r))
(printf "racket test OK: a failed read ends a close whose last frames are parked\n")

;; Section: a read fails with nothing left to write. A close of the session or of its
;; Host is clean, and the answer it waited for breaks.
(for ([scope (in-list '(session host))])
  (define-values (r _silent call) (open-waiting-rig))
  (define-values (closed served)
    (close-with-failed-read
     r (case scope
         [(session) (lambda () (close-to-finish! (rig-accepted r)))]
         [else (lambda () (host-close! (rig-exporter r) #:pending 'finish #:grace-ms #f))])))
  (expect (void? closed) (format "a ~a close that loses nothing is clean: ~s" scope closed))
  (expect (void? served) (format "the serve of a clean ~a close returns: ~s" scope served))
  (expect (eq? (car (session-vow-state call)) 'failed) "the unanswered call breaks")
  (close-rig! r))
(printf "racket test OK: a read that fails with nothing unwritten leaves its close clean\n")

;; Section: the last frame of a finish is its abort, whose loss costs the partner
;; nothing. A read that fails while the writer holds only that frame leaves the close
;; clean once the frame is written.
(let ()
  (define r (open-rig void))
  (define read-failed (make-semaphore 0))
  (define aborting? #f)
  (set-box! (rig-on-write r)
            (lambda ()
              (set! aborting? #t)
              (host-bump-progress! (rig-exporter r))
              (sync (semaphore-peek-evt read-failed))
              (sync-idle!)))
  (define-values (closed served)
    (close-with-failed-read r (lambda () (close-to-finish! (rig-accepted r)))
                            #:when (lambda () aborting?)
                            #:on-failure (lambda () (semaphore-post read-failed))))
  (expect (void? closed) (format "a finish that loses only its abort is clean: ~s" closed))
  (expect (void? served) (format "the serve of that finish is clean: ~s" served))
  (close-rig! r))
(printf "racket test OK: a finish that loses only its abort is clean\n")

;; Section: a close that cancels owes no output, so its failed read decides nothing. The
;; frame in flight does: a write that completes leaves the close clean, a write that
;; fails is its error, and the deadline ends one that never returns.
(define write-error (make-glowcap-error ERR-IO "the write failed"))
(define (cancel-over-parked-write close! parked)
  (define r (open-rig void))
  (define silent (fetch-while-serving (rig-accepted r) (rig-dialed r) "silent"))
  (hold! silent)
  (define read-failed (make-semaphore 0))
  (park-notes! r silent 1
               #:parked (lambda (r)
                          (sync (semaphore-peek-evt read-failed))
                          (sync-idle!)
                          (parked r)))
  (define-values (closed served)
    (close-with-failed-read r (lambda () (close! r))
                            #:on-failure (lambda () (semaphore-post read-failed))))
  (close-rig! r)
  (values closed served))
(define (cancel-session! r) (session-close! (rig-accepted r)))
(for ([close! (in-list (list cancel-session! (lambda (r) (host-close! (rig-exporter r)))))]
      [scope (in-list '(session host))])
  (define-values (closed served) (cancel-over-parked-write close! void))
  (expect (void? closed) (format "a cancelled ~a whose frame is written is clean: ~s" scope closed))
  (expect (void? served) (format "the serve of a cancelled ~a is clean: ~s" scope served)))
(let ()
  (define-values (closed _served)
    (cancel-over-parked-write cancel-session! (lambda (_r) (raise write-error))))
  (expect (eq? closed write-error) (format "a cancel raises its failed write: ~s" closed)))
(parameterize ([current-transport-close-ms 300])
  (define-values (closed _served) (cancel-over-parked-write cancel-session! park-until-closed))
  (expect (and (exn:fail:glowcap? closed)
               (= (exn:fail:glowcap-code closed) ERR-TIMEOUT)
               (regexp-match? #rx"queued output was not written" (exn-message closed)))
          (format "the deadline ends a cancel whose write never returns: ~s" closed)))
(printf "racket test OK: a cancelled close is decided by the frame in flight\n")

;; Section: a finish that ran out of its grace period is cancelled by the library. A read
;; that fails after that leaves the missed grace as the close's error.
(for ([scope (in-list '(session host))])
  (define-values (r silent _call) (open-waiting-rig))
  (define read-failed (make-semaphore 0))
  (park-notes! r silent 1
               #:parked (lambda (_r) (sync (semaphore-peek-evt read-failed)) (sync-idle!)))
  (define c (rig-accepted r))
  (define (close!)
    (case scope
      [(session) (session-close! c #:pending 'finish #:grace-ms 50)]
      [else (host-close! (rig-exporter r) #:pending 'finish #:grace-ms 50)]))
  (define-values (closed served)
    (close-with-failed-read r close!
                            #:when (lambda () (outbound-close-delivered? (session-outbound c)))
                            #:on-failure (lambda () (semaphore-post read-failed))))
  (expect (and (exn:fail:glowcap? closed)
               (= (exn:fail:glowcap-code closed) ERR-TIMEOUT)
               (not (regexp-match? #rx"the read failed" (exn-message closed)))
               (zero? (exn:fail:glowcap-secondary-count closed)))
          (format "a ~a finish out of grace keeps that error: ~s" scope closed))
  ;; The missed grace is the result of what was asked to finish, so the serve raises
  ;; the session's own and says nothing of its Host's.
  (expect (if (eq? scope 'session) (eq? served closed) (void? served))
          (format "the serve of a ~a finish out of grace: ~s" scope served))
  (close-rig! r))
(printf "racket test OK: a finish out of grace is a cancelled close\n")

;; Section: this side closes the transport under a read, and the transport's own close
;; takes a while. The read it interrupts is no failure, and nothing reads meanwhile.
(let ()
  (define r (open-rig void))
  (define c (rig-accepted r))
  (define closing? #f)
  (define failed-reads 0)
  (define-values (serving served) (serve-accepted r))
  (sync-idle!)
  (set-box! (rig-on-close r)
            (lambda ()
              (set! closing? #t)
              (host-bump-progress! (rig-exporter r))
              (sync-idle!)))
  (set-box! (rig-on-read r)
            (lambda () (when closing? (set! failed-reads (add1 failed-reads)) (raise read-error))))
  (define closed (within 3 "a close that interrupts its read" (lambda () (session-close! c))))
  (expect (void? closed) (format "a close that interrupts its read is clean: ~s" closed))
  (expect (sync/timeout 3 serving) "the serve of a closed session returns")
  (expect (void? (unbox served)) (format "the interrupted serve is clean: ~s" (unbox served)))
  (expect (<= failed-reads 1) (format "the reader spins on a closed transport: ~a" failed-reads))
  (close-rig! r))
(printf "racket test OK: a read interrupted by the transport's own close is no failure\n")

;; Refuse the next `count` feeds of `c` with `code`, and return a procedure that says when
;; they came, newest first.
(define library-feed (unbox host-feed-bytes))
(define (fail-feeds! c code count)
  (define failing (session-ptr c))
  (define refused '())
  (set-box! host-feed-bytes
            (lambda (ptr bytes len)
              (cond
                [(and (ptr-equal? ptr failing) (< (length refused) count))
                 (set! refused (cons (current-inexact-monotonic-milliseconds) refused))
                 code]
                [else (library-feed ptr bytes len)])))
  (lambda () refused))

(define (open-echo)
  (define r (open-rig (lambda (exporter) (host-publish exporter "echo" (lambda (_method n) n)))))
  (define echo (fetch-while-serving (rig-dialed r) (rig-accepted r) "echo"))
  (hold! echo)
  (values r echo))

(define (code-of outcome) (and (exn:fail:glowcap? outcome) (exn:fail:glowcap-code outcome)))

;; Section: the Host has no memory for a chunk three times, in the serve loop of one side
;; and in the call of the other. The same chunk is fed again at the retry interval, nothing
;; new is read before the Host takes it, and the call is answered.
(define feed-retry-ms 20)
(for ([side (in-list (list rig-accepted rig-dialed))]
      [what (in-list '("a serve" "a call"))])
  (define-values (r echo) (open-echo))
  (define refusals void)
  (define reads-while-refused 0)
  (define-values (serving served)
    (parameterize ([current-memory-retry-ms feed-retry-ms]) (serve-accepted r)))
  (sync-idle!)
  (set! refusals (fail-feeds! (side r) ERR-INTERNAL 3))
  (when (eq? side rig-accepted)
    (set-box! (rig-on-read r)
              (lambda ()
                (when (< 0 (length (refusals)) 3)
                  (set! reads-while-refused (add1 reads-while-refused))))))
  (define outcome
    (parameterize ([current-memory-retry-ms feed-retry-ms])
      (within 5 "a call over a chunk that waits for memory"
              (lambda () (session-send (rig-dialed r) echo 'echo 7)))))
  (set-box! host-feed-bytes library-feed)
  (expect (equal? outcome 7) (format "~a whose chunk waited for memory answers: ~s" what outcome))
  (define times (refusals))
  (expect (= (length times) 3) (format "~a had ~a refusals" what (length times)))
  (for ([later (in-list times)] [earlier (in-list (cdr times))])
    (expect (>= (- later earlier) feed-retry-ms)
            (format "~a fed a chunk again after ~a ms" what (- later earlier))))
  (expect (= reads-while-refused 0) "a reader read on past a chunk that waits")
  (define closed (within 5 "a close after a chunk that waited" (lambda () (session-close! (side r)))))
  (expect (void? closed) (format "a chunk that waited fails no session: ~s" closed))
  (expect (null? (host-take-failures! (session-host (side r)))) "a chunk that waits is no failure")
  (close-rig! r))
(printf "racket test OK: a chunk the Host had no memory for is fed again\n")

;; Section: the partner ends its stream behind a chunk that waits for memory. The chunk is
;; fed before the end is reported, so its call runs and the session ends clean.
(let ()
  (define ran 0)
  (define r
    (open-rig (lambda (exporter)
                (host-publish exporter "count" (lambda (_method) (set! ran (add1 ran)))))))
  (define count (fetch-while-serving (rig-dialed r) (rig-accepted r) "count"))
  (define refusals (fail-feeds! (rig-accepted r) ERR-INTERNAL 2))
  (session-tell (rig-dialed r) count 'run)
  ((rig-end-stream! r))
  (define-values (serving served)
    (parameterize ([current-memory-retry-ms feed-retry-ms]) (serve-accepted r)))
  (expect (sync/timeout 5 serving) "a serve whose stream ended returns")
  (set-box! host-feed-bytes library-feed)
  (expect (= (length (refusals)) 2) "the last chunk was not refused")
  (expect (and (void? (unbox served)) (= ran 1))
          (format "the last chunk ran ~a times, and its serve ended with ~s" ran (unbox served)))
  (hold! count)
  (close-rig! r))
(printf "racket test OK: a chunk that waits is fed before the end of its stream\n")

;; Section: the Host never has memory for the chunk. A close of the session, of its Host, or
;; one whose grace runs out ends the wait without waiting for the next try.
(for ([close! (in-list
               (list (lambda (r) (session-close! (rig-accepted r)))
                     (lambda (r) (host-close! (rig-exporter r)))
                     (lambda (r) (session-close! (rig-accepted r) #:pending 'finish #:grace-ms 50))))]
      [what (in-list '("a close" "a Host close" "a close out of grace"))])
  (define r (open-rig (lambda (exporter) (host-publish exporter "echo" (lambda (_method n) n)))))
  (define echo (fetch-while-serving (rig-dialed r) (rig-accepted r) "echo"))
  (define silent (fetch-while-serving (rig-accepted r) (rig-dialed r) "silent"))
  (define waiting (session-send-promise (rig-accepted r) silent 'wait))
  (session-flush! (rig-accepted r))
  (define refusals (fail-feeds! (rig-accepted r) ERR-INTERNAL +inf.0))
  (define-values (serving served)
    (parameterize ([current-memory-retry-ms 60000]) (serve-accepted r)))
  (define call (session-send-promise (rig-dialed r) echo 'echo 7))
  (session-flush! (rig-dialed r))
  (sync-idle!)
  (expect (= (length (refusals)) 1) (format "~a: one chunk waits: ~a" what (length (refusals))))
  (define closed (within 3 (format "~a over a chunk that waits" what) (lambda () (close! r))))
  (expect (sync/timeout 3 serving) (format "~a ends a serve whose chunk waits" what))
  (set-box! host-feed-bytes library-feed)
  (expect (not (eqv? (code-of closed) ERR-INTERNAL)) (format "~a names no memory: ~s" what closed))
  (expect (session-released? (rig-accepted r)) (format "~a releases its session" what))
  (hold! echo silent waiting call served)
  (close-rig! r))
(printf "racket test OK: a close ends the wait of a chunk\n")

;; Section: the Host refuses a chunk for good while a call is the reader. The Host never saw
;; that chunk, so nobody may read on past it to the end of the stream. The refusal ends the
;; session at once.
(let ()
  (define-values (r echo) (open-echo))
  (define c (rig-dialed r))
  (define-values (_serving _served) (serve-accepted r))
  (define refusals (fail-feeds! c ERR-INVALID-ARGUMENT +inf.0))
  (define outcome
    (within 5 "a call whose answer is refused" (lambda () (session-send c echo 'echo 7))))
  (set-box! host-feed-bytes library-feed)
  (expect (eqv? (code-of outcome) ERR-INVALID-ARGUMENT)
          (format "a call whose answer was refused says so: ~s" outcome))
  (expect (= (length (refusals)) 1) "a chunk refused for good was fed again")
  (expect (session-released? c) "a session that lost input is still read")
  (define closed (within 5 "closing after a refused chunk" (lambda () (session-close! c))))
  (expect (eqv? (code-of closed) ERR-INVALID-ARGUMENT)
          (format "a close names the refused chunk: ~s" closed))
  (close-rig! r))
(printf "racket test OK: a chunk the Host refused for good ends its session\n")

;; Section: a malformed frame waits behind the partner's hello, so the resume of held input
;; dispatches it. The library answers that resume only with a closed session, and the
;; session's failure is the one the library recorded.
(let ()
  (define exporter (make-host (crypto-random-bytes 32)))
  (define dialer (make-host (crypto-random-bytes 32)))
  (define-values (calls-in calls-out) (make-pipe))
  (define-values (replies-in replies-out) (make-pipe))
  (define ports (port-transport calls-in replies-out))
  (define trailing #"not a frame")
  (define-values (accepted _dialed)
    (establish-pair
     exporter dialer 9017
     (async-transport
      (async-transport-write-frame! ports)
      void
      (lambda (wake)
        (define taken ((async-transport-read-some! ports) wake))
        (cond
          [(bytes? taken) (begin0 (bytes-append taken trailing) (set! trailing #""))]
          [else taken]))
      (lambda () (close-input-port calls-in) (close-output-port replies-out)))
     (port-transport replies-in calls-out)))
  (define served (within 5 "a serve over a malformed tail" (lambda () (session-serve accepted))))
  (expect (eqv? (code-of served) ERR-SESSION)
          (format "a malformed tail fails its session, not a closed one: ~s" served))
  (define abort (exn:fail:glowcap-abort served))
  (expect (and abort (regexp-match? (regexp-quote (abort-info-error-name abort))
                                    (exn-message served)))
          (format "a malformed tail names its cause: ~s" served))
  (expect (session-released? accepted) "a malformed tail releases its session")
  (for ([m (in-list (list dialer exporter))])
    (within 5 "a Host close after a malformed tail" (lambda () (host-close! m)))))
(printf "racket test OK: held input that ends its session names the cause\n")

;; Section: the resume of held input is refused, and the library names no failure for it. A
;; closed session takes no more, so its reading ends clean. A Host with no memory is asked
;; again.
(for ([code (in-list (list ERR-CLOSED ERR-INTERNAL))]
      [resumes (in-list '(1 2))])
  (define-values (r echo) (open-echo))
  (define c (rig-accepted r))
  (define library-resume (unbox host-resume-feed))
  (define asked 0)
  (set-box! (async-connection-tail-resumed? (session-async c)) #f)
  (set-box! host-resume-feed
            (lambda (ptr)
              (cond
                [(ptr-equal? ptr (session-ptr c))
                 (set! asked (add1 asked))
                 (if (= asked 1) code (library-resume ptr))]
                [else (library-resume ptr)])))
  (define-values (serving served) (serve-accepted r))
  (define answer
    (within 5 "a call after a refused resume"
            (lambda () (session-send (rig-dialed r) echo 'echo 7))))
  (set-box! host-resume-feed library-resume)
  (cond
    [(= code ERR-CLOSED)
     (expect (exn:fail? answer) (format "a closed session answered: ~s" answer))
     (expect (sync/timeout 5 serving) "a serve whose resume was refused returns")
     (expect (and (void? (unbox served)) (session-released? c))
             (format "input after the end is dropped with its session: ~s" (unbox served)))]
    [else
     (expect (equal? answer 7) (format "resume refused with ~a: ~s ~s" code answer (unbox served)))])
  (expect (= asked resumes) (format "resume refused with ~a came ~a times" code asked))
  (close-rig! r))
(printf "racket test OK: a resume refused without a cause is no failure\n")
