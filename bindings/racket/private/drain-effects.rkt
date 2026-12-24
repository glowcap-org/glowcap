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
         "callback.rkt"
         "kept-thread.rkt"
         (only-in "turn.rkt" call-waiting inside-turn? park))

(provide (struct-out drain-effects)
         drain-effects-productive?
         no-drain-effects
         merge-drain-effects
         call-deferring-drains
         owe-section!
         continue-drain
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
;; reason, `between` runs, and then the effects run. One claim covers all of it.
;; The deferral ends with `body`, and it counts only on the thread that opened it,
;; so neither a listener among the effects nor a thread a behavior started can
;; leave work where nobody will look again.
;;
;; The caller has breaks off, so none can land before `between` has run. `body` and
;; the effects run with the breaks of `breakable?`. The effects run after `body`
;; has left, so a break reaches a listener that blocks among them, and the
;; next drain runs the ones behind it.
(define (call-deferring-drains m body between breakable?)
  (call-with-drain-claim
   (lambda ()
     (define claim (current-drain-claim))
     (define fx no-drain-effects)
     (define failure
       (dynamic-wind
        (lambda () (set-drain-claim-deferred! claim no-drain-effects))
        (lambda ()
          (with-handlers ([(lambda (_) #t) box])
            (parameterize-break breakable? (body))
            #f))
        (lambda ()
          (set! fx (drain-claim-deferred claim))
          (set-drain-claim-deferred! claim #f)
          (between))))
     ;; Both failures reach the caller, the one from `body` first.
     (define effects-failure
       (with-handlers ([raised-failure? values])
         (parameterize-break breakable? (run-settled-effects! m fx))
         #f))
     (cond
       [(and failure (exn:break? (unbox failure)))
        (when effects-failure (record-host-runtime-failure! m effects-failure))
        (raise (unbox failure))]
       [else (raise-retained-failures (and failure (unbox failure)) effects-failure)]))))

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
       (loop (call-waiting 'host-drain
                           (lambda () (call-in-nested-thread (drain-effects-resume current))))
             failure)]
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

;; Run what a finished bracket left, or only raise its failure when it left nothing.
(define (run-settled-effects! m fx)
  (cond
    [(or (pair? (drain-effects-fires fx)) (drain-effects-resume fx))
     (run-drain-effects+bump! m fx)]
    [(drain-effects-failure fx) => raise]))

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
;; the rest too (`continue-drain`). `thunk` therefore never blocks, and no other
;; thread runs until it returns.
;;
;; `idle-silent?` skips the bump for a pass that was not
;; `drain-effects-productive?` and whose verb ran no behavior either, so parked
;; drivers cannot wake each other in an endless idle exchange. Only a caller whose thunk commits nothing outside its
;; effects record may set it.
(define (call-with-host-pass m thunk #:idle-silent? [idle-silent? #f])
  (call-with-host/terminal
   m
   (lambda ()
     (call-as-atomic
      (lambda ()
        (call-with-values
         (lambda ()
           ;; A thunk that raises may have committed something first.
           (with-handlers ([(lambda (_) #t)
                            (lambda (error) (host-bump-progress! m) (raise error))])
             (call-noting-callbacks thunk)))
         (lambda (called-back? fx . rest)
           (unless (and idle-silent? (not called-back?) (not (drain-effects-productive? fx)))
             (host-bump-progress! m))
           (apply values fx rest))))))))

;; Record on the Host that `section` is still due, and return its fire. `section`
;; is the locked half of one more drain: it takes what `prepare` returned and
;; answers with its `drain-effects`. `prepare` runs first, outside the lock. Every
;; wait that a drain of the Host can end watches the ledger, so its thread runs the
;; section once `claim` has ended. The caller is in the atomic section that leaves
;; the work behind.
(define (owe-section! m section #:prepare [prepare void] #:claim [claim (current-drain-claim)])
  (host-owe!
   m
   #:claim claim
   (lambda (spend!)
     (define prepared (prepare))
     (with-host-drain m #:allow-released? #t
       (lambda ()
         (spend!)
         (section prepared))))))

;; The effects of a pass that stops before its work is done. The drain it belongs
;; to runs `section` as its next pass, after the effects so far have run and other
;; threads have had a turn. The section is owed until then, so a drain that ends
;; early leaves it to the next one. Every pass whose work has no small bound of its
;; own stops this way.
(define (continue-drain m section #:prepare [prepare void])
  (define owed (owe-section! m section #:prepare prepare))
  (drain-effects
   '()
   (lambda ()
     (define prepared (prepare))
     (call-with-host-pass
      m
      (lambda ()
        (settle-owed-fire! owed)
        (section prepared))))
   #t
   #f))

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
;;
;; A call from inside a behavior runs no effects at all, because a listener or a
;; dial may wait and a behavior cannot. It records what it leaves under no claim, so
;; that goes to whoever waits on the Host.
(define (with-host-drain m thunk #:allow-released? [allow-released? #f]
                         #:idle-silent? [idle-silent? #f]
                         #:effects-breakable? [effects-breakable? (lambda () #f)])
  (define turn? (inside-turn?))
  (define adopt? (not (or turn? (host-lock-held? m))))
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
  (define outer (and (not turn?) (own-drain-claim)))
  (cond
    [turn?
     (call-with-values
      (lambda () (parameterize ([current-drain-claim #f]) (locked-half)))
      (lambda (fx . rest)
        (when (drain-effects-failure fx) (raise (drain-effects-failure fx)))
        (apply values rest)))]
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
           (define (run!) (run-settled-effects! m fx))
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
      (park 'host-drain orphaned)
      (finish)))
  (when (owed-fires-orphan-evt (host-owed m))
    (void (kept-thread finish))))
