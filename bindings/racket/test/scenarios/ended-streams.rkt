#lang racket/base
;; A partner that ends its stream may still read. The session it ended writes what
;; it owes before it closes, and says so when it cannot.

(require "../../glowcap.rkt"
         "../../private/session.rkt"
         (only-in "../../private/session/transport-end.rkt"
                  arm-session-close-deadline!)
         (only-in "../../private/session/state.rkt"
                  session-close-deadline session-outbound session-released? session-wire-failure)
         (only-in "../../private/session/outbound.rkt" outbound-settled?)
         "../../private/host.rkt"
         "../../private/constants.rkt"
         "../../private/errors.rkt"
         (only-in "../../private/pump.rkt"
                  feed-bytes! handle-transport-loss! with-session-drain)
         (only-in "../../private/session/verdict.rkt" report-transport-closed!)
         (only-in "../../private/promise.rkt" session-vow-listen! session-vow-state)
         "support.rkt")

(define current-transport-close-ms
  (test-hook "session/transport-end.rkt" 'current-transport-close-ms))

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
(define (open-answer-rig #:turn-budget [turn-budget LOCAL-TURN-BUDGET-DEFAULT])
  (define r
    (open-rig #:high-water 4096 #:turn-budget turn-budget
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
  ;; Every frame was written, so the deadline may not blame the output or its reader.
  (define missed (unbox (session-wire-failure (rig-accepted r))))
  (expect (and (exn:fail:glowcap? missed)
               (= (exn:fail:glowcap-code missed) ERR-TIMEOUT)
               (regexp-match? #rx"remaining work, such as a listener, did not finish"
                              (exn-message missed)))
          (format "the deadline names the work that did not finish: ~s" missed))
  (close-rig! r))
(printf "racket test OK: a listener waiting on an ended stream does not keep its session\n")

;; Section: the partner's stream stops inside a frame, and a listener ends the thread
;; that flushes before it has reported that. The session still fails for the cut.
(let ()
  (define-values (r silent call) (open-answer-rig))
  (session-vow-listen! call (lambda (_value _broken?) (kill-thread (current-thread))))
  (define writing (make-semaphore 0))
  (define writable (make-semaphore 0))
  (set-box! (rig-on-write r)
            (lambda () (semaphore-post writing) (sync (semaphore-peek-evt writable))))
  (define teller (thread (lambda () (session-tell (rig-accepted r) silent 'first))))
  (await "the parked write" writing)
  (kill-thread teller)
  ((rig-end-stream! r) #"9:ab")
  (define owner (make-custodian))
  (define-values (serving _outcome)
    (parameterize ([current-custodian owner]) (serve-accepted r)))
  (await "the end of the stream" (rig-at-end r))
  (custodian-shutdown-all owner)
  (expect (sync/timeout 5 serving) "the custodian ends the reader")
  (semaphore-post writable)
  (await "the transport's close" (rig-closed r))
  (sync-idle!)
  (define failure (unbox (session-wire-failure (rig-accepted r))))
  (expect (and (exn:fail:glowcap? failure)
               (exn:fail:glowcap-abort failure)
               (equal? (abort-info-error-name (exn:fail:glowcap-abort failure))
                       "TruncatedFrame"))
          (format "a cut stream fails a session whose flush was ended: ~s" failure))
  (close-rig! r))
(printf "racket test OK: a cut stream is named after its flush was ended\n")

;; Section: a listener that runs last in the flush's drain starts a thread that queues
;; a long chain of local turns, and the last turn sends the partner a note. The Host
;; yields after every turn, so the flush finds the chain half run with nothing to
;; write, and still may not end the session.
(let ()
  (define-values (r silent call) (open-answer-rig #:turn-budget 1))
  (define turning (make-semaphore 0))
  (define worker #f)
  (set! worker
        (host-spawn (rig-exporter r)
                    (lambda (_method n)
                      (semaphore-post turning)
                      (if (zero? n)
                          (host-tell (rig-exporter r) silent 'note)
                          (host-tell (rig-exporter r) worker 'turn (sub1 n)))
                      (void))))
  (define listened (box #f))
  (session-vow-listen!
   call
   (lambda (_value _broken?)
     (within 5 "the writer going idle"
             (lambda ()
               (let loop ()
                 (unless (outbound-settled? (session-outbound (rig-accepted r))) (sleep 0) (loop)))))
     (thread (lambda () (host-tell (rig-exporter r) worker 'turn 2000)))
     (await "the first local turn" turning)
     (set-box! listened #t)))
  (define writing (make-semaphore 0))
  (define writable (make-semaphore 0))
  ;; The writer is idle when the listener returns, so a later write is the note.
  (define noted? #f)
  (set-box! (rig-on-write r)
            (lambda ()
              (when (unbox listened) (set! noted? #t))
              (semaphore-post writing)
              (sync (semaphore-peek-evt writable))))
  (void
   (thread
    (lambda ()
      (with-handlers ([exn:fail? void]) (session-tell (rig-accepted r) silent 'first)))))
  (await "the parked write" writing)
  ((rig-end-stream! r))
  (define owner (make-custodian))
  (define-values (serving _outcome)
    (parameterize ([current-custodian owner]) (serve-accepted r)))
  (await "the end of the stream" (rig-at-end r))
  (custodian-shutdown-all owner)
  (expect (sync/timeout 5 serving) "the custodian ends the reader")
  (expect (not (unbox listened)) "the answer was not held")
  (semaphore-post writable)
  (await "the transport's close" (rig-closed r))
  (expect (unbox listened) "the flush runs the listener")
  (expect noted? "the note of the last local turn is written before the close")
  (close-rig! r))
(printf "racket test OK: an ended stream waits for local turns a yielded drain left\n")

;; Section: what the library discards when a transport is lost fails the session
;; with the library's own cause. The cause counts once, although a caller that ended
;; right after the report leaves the next one to end the session.
(let ()
  (define-values (r answered _call send!) (open-held-rig))
  (set-box! (rig-on-write r) (lambda () (park-until-closed r)))
  (void (send!))
  (define-values (serving _outcome) (serve-accepted r))
  (await "the end of the stream" (rig-at-end r))
  (with-session-drain (rig-accepted r)
    (lambda () (report-transport-closed! (rig-accepted r) #:end TRANSPORT-ENDED)))
  (define lost
    (within 5 "losing a transport over held calls" (lambda () (handle-transport-loss! (rig-accepted r)))))
  (expect (and (exn:fail:glowcap? lost)
               (= (exn:fail:glowcap-code lost) ERR-SESSION)
               (regexp-match? #rx"ReceivedInputDiscarded" (exn-message lost))
               (zero? (exn:fail:glowcap-secondary-count lost)))
          (format "a lost transport reports the calls its session discarded: ~s" lost))
  (expect (sync/timeout 5 serving) "the serve of a lost transport returns")
  (expect (< 0 (unbox answered) 6) "the transport was lost with calls still held")
  (expect (session-released? (rig-accepted r)) "a lost transport releases its session")
  (close-rig! r))
(printf "racket test OK: a lost transport fails its session over the calls it still held\n")

;; Section: a session that already failed keeps its own cause, and what the library
;; then discards is that cause's one consequence. A cause raised by the transport
;; has no room for one, so its consequence goes to the runtime failure journal.
(define (serve-held-calls on-write #:deadline-ms [deadline-ms #f])
  (define-values (r answered _call send!) (open-held-rig))
  (set-box! (rig-on-write r)
            (lambda ()
              (sync (semaphore-peek-evt (rig-at-end r)))
              (sync (system-idle-evt))
              (on-write r)))
  (void (send!))
  (when deadline-ms (arm-session-close-deadline! (rig-accepted r) deadline-ms))
  (define served (within 5 "serving held calls" (lambda () (session-serve (rig-accepted r)))))
  (expect (< 0 (unbox answered) 6) "the session ended with calls still held")
  (close-rig! r)
  served)
(let ()
  (define missed (serve-held-calls park-until-closed #:deadline-ms 300))
  (expect (discard-kept? missed ERR-TIMEOUT)
          (format "a missed deadline keeps what was discarded: ~s" missed))
  (expect (regexp-match? #rx"queued output was not written" (exn-message missed))
          (format "the deadline names the output that was not written: ~s" missed))
  (define refused (make-glowcap-error ERR-IO "the write failed"))
  (define failed (serve-held-calls (lambda (_r) (raise refused))))
  (expect (discard-kept? failed ERR-IO)
          (format "a failed write keeps what was discarded: ~s" failed))
  (void (take-runtime-failures!))
  (define plain (make-exn:fail "the partner is gone" (current-continuation-marks)))
  (define gone (serve-held-calls (lambda (_r) (raise plain))))
  (define journal (map failure-event-primary-message (take-runtime-failures!)))
  (expect (eq? gone plain) (format "a transport's own exception stays the cause: ~s" gone))
  (expect (= 1 (for/sum ([message (in-list journal)])
                 (if (regexp-match? #rx"ReceivedInputDiscarded" message) 1 0)))
          (format "the journal holds what was discarded once: ~s" journal)))

;; The same for output. An answer that settles while the writer is parked stays in the
;; Host's queue, and no input is held.
(define (serve-late-answer on-write)
  (define parked #f)
  (define r
    (open-rig
     (lambda (exporter)
       (host-publish exporter "talk"
                     (lambda (method . _args)
                       (case method
                         [(later) (set! parked (host-defer-turn exporter)) (void)]
                         [else "reply"]))))))
  (define talk (fetch-while-serving (rig-dialed r) (rig-accepted r) "talk"))
  (define writing (make-semaphore 0))
  (define queued (make-semaphore 0))
  (set-box! (rig-on-write r)
            (lambda ()
              (semaphore-post writing)
              (sync (semaphore-peek-evt queued))
              (on-write r)))
  (session-send-promise (rig-dialed r) talk 'later)
  (session-send-promise (rig-dialed r) talk 'talk)
  (session-flush! (rig-dialed r))
  ((rig-end-stream! r))
  (define-values (serving outcome) (serve-accepted r))
  (await "the end of the stream" (rig-at-end r))
  (await "the parked write" writing)
  (resolver-fulfill! parked "late")
  (semaphore-post queued)
  (expect (sync/timeout 5 serving) "the serve of a late answer returns")
  (close-rig! r)
  (unbox outcome))
(let ()
  (define missed
    (parameterize ([current-transport-close-ms 300]) (serve-late-answer park-until-closed)))
  (expect (discard-kept? missed ERR-TIMEOUT "QueuedOutputDiscarded")
          (format "a missed deadline keeps the output that was discarded: ~s" missed))
  (define refused (make-glowcap-error ERR-IO "the write failed"))
  (define failed (serve-late-answer (lambda (_r) (raise refused))))
  (expect (discard-kept? failed ERR-IO "QueuedOutputDiscarded")
          (format "a failed write keeps the output that was discarded: ~s" failed)))
(printf "racket test OK: a failed session keeps what its end discarded as a consequence\n")

;; Section: the Host refuses a partner's frame, and the write of the abort that answers
;; it fails. The refusal is the session's error and the failed write its consequence.
(let ()
  (define r (open-rig void))
  (define c (rig-accepted r))
  (define write-error (make-glowcap-error ERR-IO "the write failed"))
  (set-box! (rig-on-write r) (lambda () (raise write-error)))
  (define served
    (within 5 "a refused frame whose abort is not written"
            (lambda () (feed-bytes! c #"not a frame") (session-serve c))))
  (expect (and (exn:fail:glowcap? served)
               (exn:fail:glowcap-abort served)
               (equal? (exn:fail:glowcap-secondary-code served) ERR-IO)
               (= (exn:fail:glowcap-secondary-count served) 1))
          (format "the refusal is kept with the write that failed after it: ~s" served))
  (close-rig! r))
(printf "racket test OK: a write that fails after another cause is its consequence\n")

;; Section: a write parked when the stream ends resumes, and every reply behind it
;; is delivered. The replies pass the high-water mark many times, so each refill
;; needs a drain that the writer's last take scheduled. Each call also sends a note
;; from a second local turn, and the Host yields after every turn, so drains keep
;; ending with work still scheduled.
(let ()
  (define count 200)
  (define answered 0)
  (define r
    (open-rig #:high-water 4096 #:turn-budget 1
              (lambda (exporter)
                (define worker
                  (host-spawn exporter
                              (lambda (_method ear n) (host-tell exporter ear 'note n) (void))))
                (host-publish exporter "echo"
                              (lambda (_method ear n)
                                (set! answered (add1 answered))
                                (host-tell exporter worker 'work ear n)
                                (list n (make-bytes 1024 7)))))))
  (define echo (fetch-while-serving (rig-dialed r) (rig-accepted r) "echo"))
  (define heard '())
  (define ear
    (session-spawn (rig-dialed r)
                   (lambda (_bcom) (lambda (_method n) (set! heard (cons n heard)) #t))))
  (define writing (make-semaphore 0))
  (define writable (make-semaphore 0))
  (set-box! (rig-on-write r)
            (lambda () (semaphore-post writing) (sync (semaphore-peek-evt writable))))
  (define replies
    (for/list ([n (in-range count)]) (session-send-promise (rig-dialed r) echo 'echo ear n)))
  (session-flush! (rig-dialed r))
  ((rig-end-stream! r))
  (define-values (serving outcome) (serve-accepted r))
  (await "the end of the stream" (rig-at-end r))
  (await "the parked write" writing)
  (expect (sync/timeout 5 (system-idle-evt)) "the write stays parked")
  (expect (< 0 answered (quotient count 4))
          (format "most calls are held behind the parked write: ~a ran" answered))
  (semaphore-post writable)
  (within 5 "the partner reading every reply"
          (lambda () (with-handlers ([exn:fail? void]) (session-serve (rig-dialed r)))))
  (define delivered
    (for/sum ([reply (in-list replies)] [n (in-naturals)])
      (if (equal? (session-vow-state reply) (list 'ok n (make-bytes 1024 7))) 1 0)))
  (expect (= delivered count) (format "every reply is delivered: ~a of ~a" delivered count))
  (expect (equal? (reverse heard) (for/list ([n (in-range count)]) n))
          (format "every note is delivered in order: ~a of ~a" (length heard) count))
  (expect (sync/timeout 5 serving) "the serve of a resumed write returns")
  (expect (void? (unbox outcome)) (format "the serve of a resumed write is clean: ~s" (unbox outcome)))
  (close-rig! r))
(printf "racket test OK: a write parked at the end of a stream resumes and delivers every reply\n")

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
