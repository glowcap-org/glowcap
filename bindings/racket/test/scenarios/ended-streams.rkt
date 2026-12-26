#lang racket/base
;; A partner that ends its stream may still read. The session it ended writes what
;; it owes before it closes, and says so when it cannot.

(require racket/random
         "../../glowcap.rkt"
         "../../private/session.rkt"
         (only-in "../../private/session/state.rkt"
                  arm-session-close-deadline! session-close-deadline session-released?
                  session-wire-failure)
         "../../private/host.rkt"
         "../../private/async.rkt"
         "../../private/constants.rkt"
         "../../private/errors.rkt"
         (only-in "../../private/pump.rkt" handle-transport-loss!)
         (only-in "../../private/promise.rkt" session-vow-listen! session-vow-state)
         "support.rkt")

;; One session over pipes, seen from its accepting side. `end-stream!` ends the
;; dialing side's stream and leaves that side reading. `on-write` runs before
;; each frame the accepting side writes, and `on-read` before each read.
;; `unanswered` holds the resolver of the last call to the dialing side's "silent".
(struct rig (exporter dialer accepted dialed end-stream!
             on-write on-read at-end closed closes on-close unanswered))

(define (open-rig publish! #:high-water [high-water #f])
  (define-values (calls-in calls-out) (make-pipe))
  (define-values (replies-in replies-out) (make-pipe))
  (define exporter (make-host (crypto-random-bytes 32)))
  (define dialer (make-host (crypto-random-bytes 32)))
  (when high-water (host-set-session-limits! exporter #:outbound-high-water-bytes high-water))
  (publish! exporter)
  ;; Its answer waits, so the dialing side writes nothing after its stream ended.
  (define unanswered (box #f))
  (host-publish dialer "silent"
                (lambda (_method . _args) (set-box! unanswered (host-defer-turn dialer)) (void)))
  (define ports (port-transport calls-in replies-out))
  (define on-write (box void))
  (define on-read (box void))
  (define at-end (make-semaphore 0))
  (define closed (make-semaphore 0))
  (define closes (box 0))
  (define on-close (box void))
  (define-values (accepted dialed)
    (establish-pair
     exporter dialer 9012
     (async-transport
      (lambda (frame)
        ((unbox on-write))
        ((async-transport-write-frame! ports) frame))
      (async-transport-flush! ports)
      (lambda (wake)
        ((unbox on-read))
        (define taken ((async-transport-read-some! ports) wake))
        (when (eof-object? taken) (semaphore-post at-end))
        taken)
      (lambda ()
        (set-box! closes (add1 (unbox closes)))
        ((unbox on-close))
        (semaphore-post closed)
        ((async-transport-close! ports))))
     (port-transport replies-in calls-out)))
  (rig exporter dialer accepted dialed (lambda () (close-output-port calls-out))
       on-write on-read at-end closed closes on-close unanswered))

(define (close-rig! r)
  (for ([m (in-list (list (rig-dialer r) (rig-exporter r)))])
    (within 5 "a Host close after an ended stream" (lambda () (host-close! m)))))

;; Fetch from a partner that serves only until the fetch settles.
(define (fetch-while-serving c partner name)
  (define serving
    (thread (lambda () (with-handlers ([exn:break? void]) (session-serve partner)))))
  (define fetched (within 5 (format "the fetch of ~a" name) (lambda () (session-fetch c name))))
  (when (exn? fetched) (raise fetched))
  (break-thread serving)
  (expect (sync/timeout 5 serving) "a broken serve returns")
  fetched)

;; Serve the accepting side on a thread, and return it with the box its outcome
;; lands in.
(define (serve-accepted r)
  (define outcome (box 'unfinished))
  (values
   (thread
    (lambda ()
      (set-box! outcome (with-handlers ([exn:fail? values]) (session-serve (rig-accepted r))))))
   outcome))

(define (park-until-closed r)
  (sync (semaphore-peek-evt (rig-closed r)))
  (error "the channel closed under a parked write"))

;; Section: the partner calls, ends its stream at once, and still receives every
;; frame. The first write waits until the end of the stream was read and every
;; thread is at rest, so each frame is written after that end. One answer settles
;; only then, so a drain adds a frame to a flush already under way. A reader ended
;; with its custodian during the flush changes nothing.
(for ([killed? (in-list '(#f #t))])
  (define parked #f)
  (define r
    (open-rig
     (lambda (exporter)
       (host-publish exporter "talk"
                     (lambda (method . args)
                       (case method
                         [(talk)
                          (for ([n (in-range 5)]) (host-tell exporter (car args) 'note n))
                          "reply"]
                         [else (set! parked (host-defer-turn exporter)) (void)]))))))
  (define talk (fetch-while-serving (rig-dialed r) (rig-accepted r) "talk"))
  (define heard '())
  (define ear
    (session-spawn (rig-dialed r)
                   (lambda (_bcom) (lambda (_method n) (set! heard (cons n heard)) #t))))
  (define writable (make-semaphore 0))
  (define writing (make-semaphore 0))
  (set-box! (rig-on-write r)
            (lambda () (semaphore-post writing) (sync (semaphore-peek-evt writable))))
  (define later (session-send-promise (rig-dialed r) talk 'later))
  (define reply (session-send-promise (rig-dialed r) talk 'talk ear))
  (session-flush! (rig-dialed r))
  ((rig-end-stream! r))
  (define owner (make-custodian))
  (define-values (serving outcome)
    (parameterize ([current-custodian owner]) (serve-accepted r)))
  (await "the end of the stream" (rig-at-end r))
  (await "the first write" writing)
  (expect (sync/timeout 5 (system-idle-evt)) "the session waits for its partner to read")
  (expect (unbox (session-close-deadline (rig-accepted r)))
          "the end of the stream arms the close deadline")
  (when killed?
    (custodian-shutdown-all owner)
    (expect (sync/timeout 5 serving) "the custodian ends the reader"))
  (resolver-fulfill! parked "late")
  (semaphore-post writable)
  (within 5 "the partner reading to the end"
          (lambda () (with-handlers ([exn:fail? void]) (session-serve (rig-dialed r)))))
  (expect (equal? (reverse heard) '(0 1 2 3 4))
          (format "a partner that ended its stream hears every tell: ~s" (reverse heard)))
  (expect (equal? (session-vow-state reply) '(ok . "reply"))
          (format "a partner that ended its stream receives its reply: ~s" (session-vow-state reply)))
  (expect (equal? (session-vow-state later) '(ok . "late"))
          (format "an answer settled during the flush is sent: ~s" (session-vow-state later)))
  (await "the transport's close" (rig-closed r))
  (expect (not (unbox (session-wire-failure (rig-accepted r))))
          (format "a flushed session has no failure: ~s"
                  (unbox (session-wire-failure (rig-accepted r)))))
  (cond
    [killed? (expect (eq? (unbox outcome) 'unfinished) "a killed serve returned")]
    [else
     (expect (sync/timeout 5 serving) "the serve of an ended stream returns")
     (expect (void? (unbox outcome)) (format "the serve ends cleanly: ~s" (unbox outcome)))])
  (close-rig! r)
  (expect (session-released? (rig-accepted r)) "an ended stream leaves its session released")
  (expect (= (unbox (rig-closes r)) 1) "the transport closes once"))
(printf "racket test OK: a partner that ends its stream still receives every frame\n")

;; Section: a stream that ends while the Host still holds its calls. One reply
;; passes the session's high-water mark, so each call answered holds the ones behind
;; it until the writer takes that reply. The writer's own queue is full after a few
;; such replies, and its first write is parked, so the rest stay held. The mark still
;; admits this side's own small call, which one byte would refuse.
(define held-reply (make-bytes (quotient (* DEFAULT-FRAME-CAP 7) 8) 7))
(define (open-held-rig)
  (define answered (box 0))
  (define r
    (open-rig #:high-water 4096
              (lambda (exporter)
                (host-publish exporter "bulk"
                              (lambda (_method . _args)
                                (set-box! answered (add1 (unbox answered)))
                                held-reply)))))
  (define bulk (fetch-while-serving (rig-dialed r) (rig-accepted r) "bulk"))
  (define silent (fetch-while-serving (rig-accepted r) (rig-dialed r) "silent"))
  ;; Nobody reads for the dialer now, so this call stays unanswered.
  (define call (session-send-promise (rig-accepted r) silent 'wait))
  (session-flush! (rig-accepted r))
  (values r answered call
          ;; Send the calls and end the stream.
          (lambda ()
            (define replies
              (for/list ([_ (in-range 6)]) (session-send-promise (rig-dialed r) bulk 'read)))
            (session-flush! (rig-dialed r))
            ((rig-end-stream! r))
            replies)))

;; Each reply written makes room for the next held call.
(let ()
  (define-values (r answered call send!) (open-held-rig))
  (define writable (make-semaphore 0))
  (set-box! (rig-on-write r) (lambda () (sync (semaphore-peek-evt writable))))
  (define state-at-close #f)
  (set-box! (rig-on-close r) (lambda () (set! state-at-close (session-vow-state call))))
  (define replies (send!))
  (define-values (serving outcome) (serve-accepted r))
  (await "the end of the stream" (rig-at-end r))
  (expect (sync/timeout 5 (system-idle-evt)) "the held calls wait for room")
  (expect (< 0 (unbox answered) 6)
          (format "the stream ended with calls still held: ~a of 6 ran" (unbox answered)))
  (semaphore-post writable)
  (within 5 "the partner reading its replies"
          (lambda () (with-handlers ([exn:fail? void]) (session-serve (rig-dialed r)))))
  (expect (= (unbox answered) 6) (format "every held call runs: ~a of 6" (unbox answered)))
  (for ([reply (in-list replies)])
    (expect (equal? (session-vow-state reply) (cons 'ok held-reply))
            "every held call's reply arrives"))
  (expect (sync/timeout 5 serving) "the serve of held calls returns")
  (expect (void? (unbox outcome)) (format "the serve of held calls is clean: ~s" (unbox outcome)))
  (expect (and (pair? state-at-close) (eq? (car state-at-close) 'failed))
          (format "the retirement's actions drain before the transport closes: ~s" state-at-close))
  (close-rig! r))
(printf "racket test OK: calls held when their stream ends are answered before the close\n")

;; Section: calls held for room run while the writer is parked, although the reader
;; itself waits for that writer. The first write parks until the partner's calls
;; are in: one is answered, one is held, and the third is refused for room. The
;; reply then taken makes room for the held call before its own write parks.
(let ()
  (define answered 0)
  (define r
    (open-rig #:high-water 4096
              (lambda (exporter)
                (host-publish exporter "bulk"
                              (lambda (_method . _args)
                                (set! answered (add1 answered))
                                (make-bytes 8192 7))))))
  (define bulk (fetch-while-serving (rig-dialed r) (rig-accepted r) "bulk"))
  (define silent (fetch-while-serving (rig-accepted r) (rig-dialed r) "silent"))
  (define writing (make-semaphore 0))
  (define writable (make-semaphore 0))
  (set-box! (rig-on-write r)
            (lambda () (semaphore-post writing) (semaphore-wait writable)))
  (define (send-calls! count)
    (for ([_ (in-range count)]) (session-send-promise (rig-dialed r) bulk 'read))
    (expect (sync/timeout 5 (system-idle-evt)) "the accepting side reads the calls"))
  (void
   (thread
    (lambda ()
      (with-handlers ([exn:fail? void]) (session-tell (rig-accepted r) silent 'first)))))
  (await "the parked write" writing)
  (send-calls! 2)
  (define-values (_serving _outcome) (serve-accepted r))
  (expect (sync/timeout 5 (system-idle-evt)) "the accepting side reads the calls")
  (expect (= answered 1) (format "the second call is held: ~a ran" answered))
  (send-calls! 1)
  ;; Every frame is two writes, its prefix and its payload.
  (for ([_ (in-range 2)])
    (semaphore-post writable)
    (await "the next write" writing))
  (expect (sync/timeout 5 (system-idle-evt)) "the reply's write parks")
  (expect (= answered 2) (format "a taken reply lets one held call run: ~a ran" answered))
  (set-box! (rig-on-write r) void)
  (semaphore-post writable)
  (close-rig! r))
(printf "racket test OK: a held call runs while its reader waits for the writer\n")

;; Section: an answer held behind a call reaches its waiter although the writer is
;; parked on the partner. The writer's take makes the room that lets the answer in.
;; The rig returned has that call and answer on their way to the accepting side.
(define (open-answer-rig)
  (define r
    (open-rig #:high-water 4096
              (lambda (exporter)
                (host-publish exporter "bulk" (lambda (_method . _args) (make-bytes 8192 7))))))
  (define bulk (fetch-while-serving (rig-dialed r) (rig-accepted r) "bulk"))
  (define silent (fetch-while-serving (rig-accepted r) (rig-dialed r) "silent"))
  (define call (session-send-promise (rig-accepted r) silent 'wait))
  (session-flush! (rig-accepted r))
  (define partner
    (thread (lambda () (with-handlers ([exn:break? void]) (session-serve (rig-dialed r))))))
  (within 5 "the partner taking the call"
          (lambda () (let loop () (unless (unbox (rig-unanswered r)) (sleep 0) (loop)))))
  (break-thread partner)
  (sync/timeout 5 partner)
  (session-send-promise (rig-dialed r) bulk 'read)
  (resolver-fulfill! (unbox (rig-unanswered r)) "answer")
  (session-flush! (rig-dialed r))
  (values r silent call))

(let ()
  (define-values (r _silent call) (open-answer-rig))
  (define writable (make-semaphore 0))
  (set-box! (rig-on-write r) (lambda () (sync (semaphore-peek-evt writable))))
  (define answer
    (within 5 "a held answer behind a parked write"
            (lambda () (session-await (rig-accepted r) call))))
  (expect (equal? answer "answer") (format "a held answer settles its call: ~s" answer))
  (semaphore-post writable)
  (close-rig! r))
(printf "racket test OK: an answer held for room reaches its waiter while the writer waits\n")

;; Section: a listener that runs during the flush and waits for the partner that
;; ended its stream cannot keep the session. A parked write keeps the answer it
;; listens for held until the reader is gone, so only the flush can run it. The close
;; deadline ends its wait.
(let ()
  (define-values (r silent call) (open-answer-rig))
  (define entered (make-semaphore 0))
  (define left (make-semaphore 0))
  (session-vow-listen!
   call
   (lambda (_value _broken?)
     (semaphore-post entered)
     (with-handlers ([exn:fail? void]) (session-send (rig-accepted r) silent 'more))
     (semaphore-post left)))
  (define writing (make-semaphore 0))
  (define writable (make-semaphore 0))
  (set-box! (rig-on-write r)
            (lambda () (semaphore-post writing) (sync (semaphore-peek-evt writable))))
  (void
   (thread
    (lambda ()
      (with-handlers ([exn:fail? void]) (session-tell (rig-accepted r) silent 'first)))))
  (await "the parked write" writing)
  (define owner (make-custodian))
  ((rig-end-stream! r))
  (arm-session-close-deadline! (rig-accepted r) 500)
  (define-values (serving _outcome)
    (parameterize ([current-custodian owner]) (serve-accepted r)))
  (await "the end of the stream" (rig-at-end r))
  (custodian-shutdown-all owner)
  (expect (sync/timeout 5 serving) "the custodian ends the reader")
  (expect (not (sync/timeout 0 entered)) "the answer was not held")
  (semaphore-post writable)
  (await "the listener of the held answer" entered)
  (await "the end of the listener's wait" left)
  (within 5 "the release of a session its listener waited on"
          (lambda ()
            (let loop () (unless (session-released? (rig-accepted r)) (sleep 0) (loop)))))
  (close-rig! r))
(printf "racket test OK: a listener waiting on an ended stream does not keep its session\n")

;; Section: what the library discards when a transport is lost fails the session
;; with the library's own cause.
(let ()
  (define-values (r answered _call send!) (open-held-rig))
  (set-box! (rig-on-write r) (lambda () (park-until-closed r)))
  (void (send!))
  (define-values (serving _outcome) (serve-accepted r))
  (await "the end of the stream" (rig-at-end r))
  (define lost
    (within 5 "losing a transport over held calls" (lambda () (handle-transport-loss! (rig-accepted r)))))
  (expect (and (exn:fail:glowcap? lost)
               (= (exn:fail:glowcap-code lost) ERR-SESSION)
               (regexp-match? #rx"ReceivedInputDiscarded" (exn-message lost)))
          (format "a lost transport reports the calls its session discarded: ~s" lost))
  (expect (sync/timeout 5 serving) "the serve of a lost transport returns")
  (expect (< 0 (unbox answered) 6) "the transport was lost with calls still held")
  (expect (session-released? (rig-accepted r)) "a lost transport releases its session")
  (close-rig! r))
(printf "racket test OK: a lost transport fails its session over the calls it still held\n")

;; Section: how the session of an ended stream reports output it could not write.
;; One call's reply is on its way when the stream ends. `on-read` runs before the
;; read behind that call, once the reply's write has begun.
(define (serve-one-reply on-write #:on-read [on-read void] #:deadline-ms [deadline-ms #f])
  (define answered? #f)
  (define r
    (open-rig
     (lambda (exporter)
       (host-publish exporter "echo"
                     (lambda (_method . args) (set! answered? #t) (car args))))))
  (define echo (fetch-while-serving (rig-dialed r) (rig-accepted r) "echo"))
  (define writing (make-semaphore 0))
  (set-box! (rig-on-write r) (lambda () (semaphore-post writing) (on-write r)))
  (define reply (session-send-promise (rig-dialed r) echo 'echo "reply"))
  (session-flush! (rig-dialed r))
  (set-box! (rig-on-read r)
            (lambda () (when answered? (await "the reply's write" writing) (on-read))))
  ((rig-end-stream! r))
  (when deadline-ms (arm-session-close-deadline! (rig-accepted r) deadline-ms))
  (define served (within 3 "serving an ended stream" (lambda () (session-serve (rig-accepted r)))))
  (expect (session-released? (rig-accepted r)) "a failed serve releases its session")
  (expect (= (unbox (rig-closes r)) 1) "a failed serve closes its transport once")
  (close-rig! r)
  served)

;; A write that fails after the end of the stream is the session's failure.
(let ()
  (define refused (make-exn:fail "the partner is gone" (current-continuation-marks)))
  (define served
    (serve-one-reply (lambda (r)
                       (sync (semaphore-peek-evt (rig-at-end r)))
                       (sync (system-idle-evt))
                       (raise refused))))
  (expect (eq? served refused) (format "serve raises the write's own failure: ~s" served)))

;; A partner that never reads holds the session only until the close deadline.
(let ()
  (define served (serve-one-reply park-until-closed #:deadline-ms 300))
  (expect (and (exn:fail:glowcap? served) (= (exn:fail:glowcap-code served) ERR-TIMEOUT))
          (format "serve raises the missed deadline: ~s" served)))

;; A read that fails ends the session at once, whatever is still queued. No
;; deadline is near, and the parked write ends only when the transport closes.
(let ()
  (define failed (make-exn:fail "the read failed" (current-continuation-marks)))
  (define served
    (serve-one-reply park-until-closed
                     #:on-read (lambda () (raise failed))))
  (expect (eq? served failed) (format "serve raises the read's own failure: ~s" served)))
(printf "racket test OK: an ended stream's unwritten output fails its session\n")
