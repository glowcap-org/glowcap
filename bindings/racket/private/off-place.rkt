#lang racket/base
;; Internal: transport calls that wait on a partner, run off the Racket place.
;;
;; Marking a call `#:blocking?` only keeps the collector cooperative: made on a
;; Racket thread it stops every green thread in the place, the close deadline's
;; included. `call/off-place` makes the call on an OS thread of its own, so only
;; the caller parks.
;;
;; A lane is one direction of a connection and runs at most one such call at a
;; time. The running call holds its lane, never the thread that asked for it.
;; `kill-thread` and `custodian-shutdown-all` end a thread with no cleanup, while
;; the C call goes on using the handle and every buffer it was given. So the
;; call itself keeps those buffers alive and frees what it produced, and its
;; lane turns idle once it returns, whether or not anyone still waits for it.
;; Whoever frees the handle waits for idle lanes, not for a thread.

(require ffi/unsafe
         ffi/unsafe/atomic
         ffi/unsafe/os-async-channel
         ffi/unsafe/os-thread
         "async.rkt"
         "constants.rkt"
         "ffi-shared.rkt"
         "kept-thread.rkt"
         "turn.rkt")

(provide make-lane call-when-idle call/off-place begin-read-frame/off-place await-call resumable-read)

;; A semaphore that is posted exactly while no call runs on the lane.
(define (make-lane) (make-semaphore 1))

(define (idle? lane)
  (and (semaphore-try-wait? lane)
       (begin (semaphore-post lane) #t)))

;; Wait until no call runs on any of `lanes`, then answer the one value of
;; `proc`, run in atomic mode so no call can start until it returns. The wait
;; holds nothing, so a caller killed there leaves the lanes as they were. `proc`
;; may raise and must not wait for another Racket thread. Only the wait is
;; breakable, as `breaks?` says.
(define (call-when-idle lanes proc #:breaks? [breaks? (break-enabled)])
  (refuse-wait-in-turn 'connection)
  (parameterize-break #f
    (let loop ()
      (parameterize-break breaks?
        (for ([lane (in-list lanes)]) (park 'connection (semaphore-peek-evt lane))))
      (define answer
        (call-as-atomic (lambda () (and (andmap idle? lanes) (box (proc))))))
      (if answer (unbox answer) (loop)))))

;; Start `run` on its own OS thread and hold `lane` until it returns. Answers a
;; pair of an event that is ready once it returned and a procedure that then
;; answers its outcome. Runs in atomic mode, so no kill lands
;; between the start and the thread that ends it. An OS thread cannot post a
;; Racket semaphore, which is why a keeper waits for it.
;;
;; Every call pays for one OS thread, one keeper thread and one channel, and all
;; of them end with the call. A worker kept for each connection would need its
;; release to stop it, and a place can exit without running finalizers, which
;; would strand the worker for the life of the process.
;;
;; A Racket built without OS threads makes the call here, on the place's own
;; thread, so every green thread stops until it returns.
(define (start-call lane run)
  (cond
    [(os-thread-enabled?)
     (define returned (make-os-async-channel))
     (define outcome (box #f))
     (call-in-os-thread (lambda () (os-async-channel-put returned (run))))
     (semaphore-try-wait? lane)
     ;; The keeper turns the lane idle, so it outlives the caller's custodian.
     (define keeper
       (kept-thread
        (lambda ()
          (set-box! outcome (park 'connection returned))
          (semaphore-post lane))))
     (cons keeper (lambda () (unbox outcome)))]
    [else
     (define outcome (run))
     (cons always-evt (lambda () outcome))]))

;; The longest transport diagnostic an off-place call keeps.
(define DIAGNOSTIC-CAP 512)

;; Start the C transport call `(raw handle arg …diagnostic)` once `lane` is idle
;; and return `(values done take)`. `done` is ready once C returned, and `take`
;; then answers `(values rc diagnostic result)`. `live-handle` answers the handle,
;; or raises once it is released. It runs in the atomic section that starts the
;; call, so a release either sees the call on its lane or wins first.
;;
;; `arg` often carries only the raw address of another buffer. That buffer goes
;; in `borrowed`, and the call keeps it alive until C returns.
;;
;; `finish` turns the return code into `result` on the OS thread, while the lane
;; is still held. It frees whatever C handed over, and it must not raise.
;;
;; The archive's last-error slot is thread-local, so the call reports its
;; diagnostic through the optional caller buffer, #f when it left none.
;; Shutting the handle down is what ends the call early.
(define (begin-call/off-place lane live-handle raw arg #:borrowed [borrowed #f] #:finish [finish void]
                              #:breaks? [breaks? (break-enabled)])
  (define text (out-immobile DIAGNOSTIC-CAP))
  (define text-len (out-cell _size 0))
  ;; Takes the raw handle, never its wrapper, so a running call does not keep an
  ;; abandoned connection from its finalizer.
  (define (run handle)
    (define rc (raw handle arg text DIAGNOSTIC-CAP text-len))
    (define result (finish rc))
    (void/reference-sink arg borrowed text text-len)
    (cons rc result))
  (define started
    (parameterize-break #f
      (call-when-idle (list lane)
                      (lambda ()
                        (define handle (live-handle))
                        (start-call lane (lambda () (run handle))))
                      #:breaks? breaks?)))
  (values (car started)
          (lambda ()
            (define outcome ((cdr started)))
            (define len (min (ptr-ref text-len _size) (sub1 DIAGNOSTIC-CAP)))
            (values (car outcome)
                    (and (positive? len) (bytes->string/utf-8 (bytes<-c text len) #\uFFFD))
                    (cdr outcome)))))

;; Wait for a started call and answer what it took. The caller's breaks wait
;; for the call to return.
(define (await-call done take)
  (parameterize-break #f (park 'connection done))
  (take))

;; `begin-call/off-place`, waited for. The caller's breaks reach the wait for
;; the lane and nothing after it, so a call that started is always answered.
(define (call/off-place lane live-handle raw arg #:borrowed [borrowed #f] #:finish [finish void])
  (define breaks? (break-enabled))
  (parameterize-break #f
    (call-with-values
     (lambda ()
       (begin-call/off-place lane live-handle raw arg
                             #:borrowed borrowed #:finish finish #:breaks? breaks?))
     await-call)))

;; Start reading one managed frame through `raw` and return `(values done take)`.
;; `take` answers the frame's bytes, or `eof` at a graceful end of stream, and
;; hands any other code and its diagnostic to `refuse`, which raises. The call
;; copies the frame and hands it to `release-frame` itself, so a frame that
;; arrives for a killed reader is freed. That frame is consumed, and the next
;; read answers the one after it.
(define (begin-read-frame/off-place lane live-handle raw release-frame refuse)
  (define mf (make-GlowcapManagedFrame #f 0 0 #f (make-vector 8 0)))
  (define-values (done take)
    (begin-call/off-place
     lane live-handle raw mf
     #:finish
     (lambda (rc)
       (and (= rc OK)
            (begin0 (bytes<-c (GlowcapManagedFrame-bytes mf) (GlowcapManagedFrame-len mf))
                    (release-frame mf))))))
  (values done
          (lambda ()
            (define-values (rc diagnostic frame) (take))
            (cond
              [(= rc OK) frame]
              [(= rc ERR-CLOSED) eof]
              [else (refuse rc diagnostic)]))))

;; A session's `read-some!` over `begin`, which starts one whole-frame read and
;; answers `(values done take)`. A wake answers `'woke` and leaves the read
;; running, and the next call waits for that same read, so its frame is kept.
;; A frame already here beats a wake. One thread reads a session at a time.
;;
;; A started read consumes a frame whether or not anyone takes it, so the
;; caller's breaks reach only the wait, where a break and a taken frame exclude
;; each other. No read is running when one starts here, so its lane is idle and
;; the start does not wait.
(define (resumable-read begin)
  (define pending #f)
  (lambda (wake-evt)
    (define wait (read-waiter))
    (parameterize-break #f
      (unless pending
        (set! pending (call-with-values begin cons)))
      (define done (wrap-evt (car pending) (lambda (_) 'done)))
      (cond
        [(or (sync/timeout 0 done) (eq? (wait done wake-evt) 'done))
         (define take (cdr pending))
         (set! pending #f)
         (take)]
        [else 'woke]))))
