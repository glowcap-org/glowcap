#lang racket/base
;; Internal: what a locked drain leaves to run once the Host lock releases, and
;; the one choreography that runs it. `with-host-drain` is the bracket every
;; Host-driving path shares. The drains themselves live in `action.rkt` and
;; `loop/stepper.rkt`, and `pump.rkt` owns the reader that defers their effects.

(require ffi/unsafe/atomic
         "errors.rkt"
         "host/state.rkt"
         "host/owed-fires.rkt"
         "vat.rkt"
         "kept-thread.rkt")

(provide (struct-out drain-effects)
         drain-effects-productive?
         no-drain-effects
         merge-drain-effects
         call-deferring-drains
         call-with-host-pass
         with-host-drain
         run-drain-effects!
         run-orphaned-fires!
         run-owed-fires-after-release!)

;; What one locked drain hands back to run once the host lock releases: the
;; deferred fires (settled vows' listeners, dial executors, the close commit
;; of a session whose writer already exited). Everything here must run post-lock: a dial is a
;; connect syscall plus a whole keyed handshake, and a listener is application
;; code that may pump. A feed under the reader gate leaves this record for the
;; gate's release (`call-deferring-drains`).
;; Socket writes are never here: each session's writer thread owns them.
;; `failure` is what the drain raises: a callback failure it latched, or its
;; own refusal. The effects beside it are already committed, so
;; `run-drain-effects!` runs them first and raises it last.
(struct drain-effects (fires resume popped? failure))
(define no-drain-effects (drain-effects '() #f #f #f))

;; A drain pass advanced state exactly when it popped at least one action or,
;; on a loop-backed host, ran a driver step that observed work or a callback;
;; `popped?` records that at the drain, because an action can retire state (an
;; unwrapped session's release, for one) while leaving no fire behind. The
;; close drivers and the loop-backed idle drain bump host progress only for
;; such a pass: an idle pass stays silent, which keeps two threads parked on
;; the progress event from waking each other in an endless idle exchange.
(define (drain-effects-productive? fx)
  (or (drain-effects-popped? fx)
      (pair? (drain-effects-fires fx))
      (and (drain-effects-resume fx) #t)))

;; Run `body` with every drain inside it leaving its effects for the end. A reader
;; uses this to run nothing while it holds the reader gate. `body` ends for any
;; reason, `between` runs, and then the effects run and one bump follows. One
;; claim covers all of it. The deferral ends with `body`, and it counts only on
;; the thread that opened it, so neither a listener among the effects nor a thread
;; a behavior started can leave work where nobody will look again.
(define (call-deferring-drains m body between)
  (call-with-drain-claim
   (lambda ()
     (define claim (current-drain-claim))
     (dynamic-wind
      (lambda () (set-drain-claim-deferred! claim no-drain-effects))
      body
      (lambda ()
        (define fx (drain-claim-deferred claim))
        (set-drain-claim-deferred! claim #f)
        (between)
        (run-drain-effects+bump! m fx))))))

;; Run the post-lock half of a drain: fire deferred dials / settles / closes.
;; The caller holds the claim that owns the fires, so whatever ends this early
;; leaves the rest to the next drain.
(define (run-drain-effects! m fx)
  (let loop ([current fx] [earlier #f])
    (for ([fire (in-list (drain-effects-fires current))])
      (with-handlers ([converts-to-broken?
                       (lambda (error)
                         (record-host-runtime-failure! m error)
                         (void))])
        (fire)))
    (define failure (first-drain-failure earlier (drain-effects-failure current)))
    (cond
      [(drain-effects-resume current)
       ;; An FFI yield is an explicit scheduler boundary. Run its continuation
       ;; in a nested Racket thread: the caller still joins the complete drain,
       ;; while progress does not depend on an elapsed-time sleep or immediate
       ;; re-entry into the FFI callback's scheduler turn. The nested thread
       ;; inherits this drain's claim, so the fires it records belong here.
       (loop (call-in-nested-thread (drain-effects-resume current)) failure)]
      [failure (raise failure)])))

;; Two drain passes may each raise. The earlier failure is the one raised, and
;; it carries the later one as its secondary.
(define (first-drain-failure earlier later)
  (if (and earlier later) (retain-cleanup-failure earlier later) (or earlier later)))

;; Run a drain's effects, then wake every parked pump for what they changed. The
;; bump runs even when an effect raises or a break interrupts them: a skipped bump
;; strands a waiter, and a spare one is harmless.
(define (run-drain-effects+bump! m fx)
  (dynamic-wind
   void
   (lambda () (run-drain-effects! m fx))
   (lambda () (host-bump-progress! m))))

;; Merge two drain-effects records in FIFO order (earlier first). Used when a
;; bracket that defers its effects runs further locked drains.
(define (merge-drain-effects a b)
  (drain-effects
   (append (drain-effects-fires a) (drain-effects-fires b))
   (cond
     [(and (drain-effects-resume a) (drain-effects-resume b))
      (lambda ()
        (merge-drain-effects
         ((drain-effects-resume a))
         ((drain-effects-resume b))))]
     [(drain-effects-resume a)]
     [(drain-effects-resume b)]
     [else #f])
   (or (drain-effects-popped? a) (drain-effects-popped? b))
   (first-drain-failure (drain-effects-failure a) (drain-effects-failure b))))

;; The locked half of a drain. Run `thunk` under the Host lock, wake whoever
;; watches the Host, and return the `drain-effects` and any extra values `thunk`
;; returned. All of it is one atomic section, and this is the one rule that keeps
;; the library's work from being stranded: a kill or a break lands before the
;; verb commits, or after the drain has taken everything the verb queued and
;; recorded it on the Host. A drain that stops before the library is dry records
;; the rest too (`owe-drain!`), and a loop's drain posts the loop's own wake.
;; `thunk` therefore never blocks. It runs with the caller's break setting,
;; because a thread that a behavior starts inherits it.
;;
;; `idle-silent?` skips the bump for a pass that was not
;; `drain-effects-productive?`, so parked drivers cannot wake each other in an
;; endless idle exchange. Only a caller whose thunk commits nothing outside its
;; effects record may set it.
(define (call-with-host-pass m thunk #:idle-silent? [idle-silent? #f])
  (define breakable? (break-enabled))
  (call-with-host/terminal
   m
   (lambda ()
     (call-as-atomic
      (lambda ()
        (parameterize-break breakable?
          (call-with-values
           (lambda ()
             ;; A thunk that raises may have committed something first.
             (with-handlers ([(lambda (_) #t)
                              (lambda (error) (host-bump-progress! m) (raise error))])
               (thunk)))
           (lambda (fx . rest)
             (unless (and idle-silent? (not (drain-effects-productive? fx)))
               (host-bump-progress! m))
             (apply values fx rest)))))))))

;; The one drain choreography every host-driving path shares. The locked half
;; (`call-with-host-pass`) runs `thunk`, which commits a verb and returns the
;; `drain-effects` of draining what it queued (most sites end in
;; `drain-host-actions!`, and some substitute `no-drain-effects` or a merged
;; record), plus any extra values. Its effects (dials, listener fires) run after the
;; lock releases, every parked pump wakes, and the extra values go back to the
;; caller. Inside `call-deferring-drains` the effects wait for that call's end.
;; `effects-breakable?` is asked after the lock releases, for a caller that
;; defers breaks: #t runs the effects with breaks on.
;;
;; One claim covers the lock half, every resumed pass, and the effects, so
;; whatever ends this call gives each unrun fire to the next drain. That drain
;; adopts them here, ahead of its own. A call from inside the Host lock adopts
;; nothing, because its effects run before that lock releases.
(define (with-host-drain m thunk #:allow-released? [allow-released? #f]
                         #:idle-silent? [idle-silent? #f]
                         #:effects-breakable? [effects-breakable? (lambda () #f)])
  (define adopt? (not (host-lock-held? m)))
  ;; The drain's effects with the adopted fires ahead of them, then its values.
  (define (locked-half)
    (call-with-host-pass
     m
     #:idle-silent? idle-silent?
     (lambda ()
       (unless allow-released? (refuse-released-host m))
       (define orphans (if adopt? (adopt-owed-fires! (host-owed m)) '()))
       (if (null? orphans)
           (thunk)
           (call-with-values
            thunk
            (lambda (fx . rest)
              (apply values
                     (merge-drain-effects (drain-effects orphans #f #t #f) fx)
                     rest)))))))
  (define outer (own-drain-claim))
  (cond
    [(and outer (drain-claim-deferred outer))
     (call-with-values
      locked-half
      (lambda (fx . rest)
        (set-drain-claim-deferred!
         outer (merge-drain-effects (drain-claim-deferred outer) fx))
        (apply values rest)))]
    [else
     (call-with-drain-claim
      (lambda ()
        (call-with-values
         locked-half
         (lambda (fx . rest)
           (define (run!)
             (cond
               [(or (pair? (drain-effects-fires fx)) (drain-effects-resume fx))
                (run-drain-effects+bump! m fx)]
               [(drain-effects-failure fx) => raise]))
           (if (effects-breakable?) (parameterize-break #t (run!)) (run!))
           (apply values rest)))))]))

;; Run the fires nobody is left to run, and drive nothing else. A wait that does
;; not drain the Host calls this before each park on `host-progress-evt`, which
;; stays ready while there is an orphan.
(define (run-orphaned-fires! m)
  (when (owed-fires-orphaned? (host-owed m))
    (with-host-drain m (lambda () no-drain-effects)
                     #:allow-released? #t #:idle-silent? #t)))

;; A released Host still runs every fire it owes. Nothing drains it again, so its
;; release calls this, and a thread of its own runs whatever is an orphan now or
;; becomes one before the last live drain ends. The release does not wait for that
;; thread, because a listener may itself wait for the release.
(define (run-owed-fires-after-release! m)
  (define (finish)
    (run-orphaned-fires! m)
    (define orphaned (owed-fires-orphan-evt (host-owed m)))
    (when orphaned
      (sync orphaned)
      (finish)))
  (when (owed-fires-orphan-evt (host-owed m))
    (void (kept-thread finish))))
