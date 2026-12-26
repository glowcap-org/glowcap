#lang racket/base
;; Internal: distributed GC (ADR-0025), opt-in and off by default. Owns
;; `session-with-gc!` / recursive value tracking / `drain-gc!`, the weak per-Host
;; state table, the finalizer park, and the Host release verbs for references
;; and vows. Session keeps CapTP verbs that call these.

(require ffi/unsafe
         ffi/unsafe/atomic
         "constants.rkt"
         "ffi-host.rkt"
         "errors.rkt"
         "value.rkt"
         (only-in "abi-value.rkt" ref->c)
         "vat.rkt"
         "host/state.rkt"
         "action.rkt"
         (only-in "promise.rkt" session-vow? retain-vow-id)
         "pump.rkt"
         "session/state.rkt")

;; Session state supplies `session-host`; pump owns the shared drain helpers.

(provide session-with-gc!
         session-gc-enabled?
         session-release!
         adopt-host-reference
         host-retain-reference
         host-release-reference!
         release-host-unit!
         track-ref!
         track-vow!
         park-vow-release!
         track-host-argument!
         discard-host-argument!
         track-argument!
         track-arguments!
         drain-gc!
         drain-host-gc!
         host-gc-pending?)

;; A Host with an opted-in connection carries a gc-state in this weak table.
;; A projected ref may be homed on a sibling session and outlive the session
;; through which it arrived, so the finalizer queue follows Host authority.
(define gc-states (make-weak-hasheq))
;; Opt-in remains per session even though the resulting finalizer state is Host-owned.
(define gc-enabled-connections (make-weak-hasheq))
;; Finalizer disarm tickets are binding state, not part of capability equality.
(define ref-gc-tokens (make-weak-hasheq))

;; The Host-wide GC state: finalizers park ids on `queued`, newest first. A
;; Host-owner thread moves them to `pending`, oldest first, and performs the FFI
;; release. Every change is one short atomic section, so a thread killed in a
;; drain leaves the queue open to the next one, and no token can land after
;; retirement has consumed its FFI owner.
(struct gc-state (queued pending retired?))

(define (make-gc-state)
  (gc-state (box '()) (box '()) (box #f)))

(define (host-gc-state m)
  (hash-ref! gc-states m make-gc-state))

;; Finalizers only enqueue and wake the Host owner, in one atomic section. Answers
;; whether the queue took the releases.
(define (enqueue-releases! weak-host gs releases)
  (call-as-atomic
   (lambda ()
     (define queued (gc-state-queued gs))
     (and (pair? releases)
          (not (unbox (gc-state-retired? gs)))
          (let ()
            (for ([release (in-list releases)])
              (set-box! queued (cons release (unbox queued))))
            (define m (weak-box-value weak-host))
            (when m (host-bump-progress! m))
            #t)))))

(define (queue-release! weak-host gs release)
  (enqueue-releases! weak-host gs (list release)))

(define (retire-host-gc! m)
  (define gs (hash-ref gc-states m #f))
  (when gs
    (call-as-atomic
     (lambda ()
       (set-box! (gc-state-retired? gs) #t)
       (set-box! (gc-state-pending gs) '())
       (set-box! (gc-state-queued gs) '())))
    (hash-remove! gc-states m)))

;; Opt this session into distributed GC (ADR-0025), off by default. Once on,
;; every capability occurrence projected through fetch, a fulfilled far
;; operation, or a delivered argument releases its Host retain when Racket's
;; collector reclaims it, so the partner can release the matching export.
;; Collection follows the collector's schedule; once parked, every release
;; remains owned until FFI commit. Fresh and cached session-enliven results
;; each own an application retain. A spawned actor's reference is owned whether
;; or not the session opted in, and a publication's is never tracked.
;; Returns the session for chaining.
(define (session-with-gc! c)
  (hash-set! gc-enabled-connections c #t)
  (host-gc-state (session-host c))
  c)

;; Snapshot this session's opt-in when an application-facing vow is minted.
;; The vow row carries the decision through settlement; it must not infer GC
;; merely from having a home session: host-level operations and internal vows
;; do not inherit a session's application projection policy.
(define (session-gc-enabled? c)
  (and c (hash-ref gc-enabled-connections c #f) #t))

;; Register one projected capability occurrence when GC is on. The finalizer captures
;; only the integer Host id, never the `ref`, so it cannot resurrect
;; the handle whose death it waits on.
(define (track-ref! c capability)
  (when (session-gc-enabled? c)
    (track-host-ref! (session-host c) capability))
  capability)

(define (track-host-ref! m capability)
  (define gs (host-gc-state m))
  (when (ref? capability)
    (define id (ref-id capability))
    (define prior (hash-ref ref-gc-tokens capability #f))
    (when prior (set-box! prior #f))
    (define armed (box #t))
    (define weak-host (make-weak-box m))
    (hash-set! ref-gc-tokens capability armed)
    (register-finalizer capability
                        (lambda (_)
                          (when (unbox armed)
                            (queue-release! weak-host gs (cons 'ref id))))))
  capability)

;; Every public far-vow handle owns one FFI Host vow independently of the
;; opt-in capability GC policy. Its finalizer parks only the id; the Host loop
;; performs the release and publishes op:gc-answers. Spending `armed` and queuing
;; the release are one atomic section, so the vow never counts as released unheard.
(define (queue-vow-release! weak-host gs id armed)
  (call-as-atomic
   (lambda ()
     (when (and armed (unbox armed))
       (set-box! armed #f)
       (queue-release! weak-host gs (cons 'vow id))))))

(define (park-vow-release! m id armed)
  (queue-vow-release! (make-weak-box m) (host-gc-state m) id armed))

(define (track-vow! m vow id armed take-unobserved!)
  (define weak-host (make-weak-box m))
  (define gs (host-gc-state m))
  (register-finalizer vow
                      (lambda (unreachable)
                        (define outcome (take-unobserved! unreachable))
                        (when outcome (queue-argument! weak-host gs (cdr outcome)))
                        (queue-vow-release! weak-host gs id armed))))

;; Attach one finalizer unit to every capability occurrence in a value the
;; FFI Host has just projected. Container identity stays unchanged; equal
;; ids in separate leaves receive separate death rites because
;; the FFI projection minted one Host retain per occurrence.
(define (track-argument! c value)
  (when (session-gc-enabled? c)
    (track-host-argument! (session-host c) value))
  value)

(define (for-each-ref value visit)
  (let walk ([value value])
    (cond
      [(ref? value) (visit value)]
      [(list? value) (for-each walk value)]
      [(pset? value) (for-each walk (pset-items value))]
      [(tagged-arg? value) (for-each walk (tagged-arg-value value))]
      [(struct-arg? value)
       (for-each (lambda (entry) (walk (cdr entry))) (struct-arg-entries value))])))

(define (track-host-argument! m value)
  (for-each-ref value (lambda (capability) (track-host-ref! m capability)))
  value)

;; The projection belongs to the binding until the first successful return
;; or listener handoff. Queue one release for each unexposed occurrence.
(define (discard-host-argument! m value)
  (define gs (hash-ref gc-states m #f))
  (when gs (queue-argument! (make-weak-box m) gs value)))

(define (queue-argument! weak-host gs value)
  (define releases '())
  (for-each-ref value
                (lambda (capability)
                  (define prior (hash-ref ref-gc-tokens capability #f))
                  (when prior (set-box! prior #f))
                  (set! releases (cons (cons 'ref (ref-id capability)) releases))))
  (enqueue-releases! weak-host gs (reverse releases)))

(define (track-arguments! c values)
  (for-each (lambda (value) (track-argument! c value)) values)
  values)

;; One explicit release transaction. The internal commit thunk performs FFI
;; release and spends its binding token in the drain's atomic section, so neither a
;; break nor a kill separates them. After success, the Host owns
;; any drain failure: the caller must never retry an already-spent FFI unit.
;; A break is the operator interrupting the program, not the Host failing, so
;; it escapes like everywhere else in this binding: the commit is already
;; spent, and the drained work stays in the FFI queue for the next pass.
(define (release-host-unit! m commit)
  (define committed? #f)
  (with-handlers ([(lambda (raised) (not (exn:break? raised)))
                   (lambda (failure)
                     (if committed?
                         (begin (record-host-runtime-failure! m failure) (void))
                         (raise failure)))])
    (with-host-drain m
      (lambda ()
        (commit)
        (set! committed? #t)
        (drain-host-actions! m)))))

;; An explicit retain owns a fresh wrapper and mandatory finalizer. Breaks
;; stay disabled from C acquisition until adoption or transfer to the queue.
(define (host-retain-reference m capability)
  (call-with-host m
    (lambda ()
      (call-as-atomic
       (lambda ()
         (void (host-gc-state m))
         (define id
           (cond
             [(session-vow? capability) (retain-vow-id m capability 'host-retain-reference)]
             [else
              (define-values (rc retained)
                (glowcap_host_ref_retain (host-ptr m) (ref->c capability)))
              (check/host rc)
              (GlowcapReference-id retained)]))
         (adopt-host-reference m id))))))

;; Adopt one C retain or transfer it to the Host release queue on failure.
(define (adopt-host-reference m id)
  (define gs (host-gc-state m))
  (define weak-host (make-weak-box m))
  (define projected #f)
  (with-handlers ([(lambda (_) #t)
                   (lambda (failure)
                     (when projected
                       (define token (hash-ref ref-gc-tokens projected #f))
                       (when token (set-box! token #f)))
                     (queue-release! weak-host gs (cons 'ref id))
                     (raise failure))])
    (set! projected (make-ref/internal id))
    (track-host-ref! m projected)))

;; Give a capability back to the partner, now, because this application is
;; done holding it. The Host owns whether that retain corresponds to a local
;; object, a remote import, or a routed handoff. `capability` is spent afterwards.
(define (session-release! c capability)
  (host-release-reference! (session-host c) capability))

(define (host-release-reference! m capability)
  (unless (ref? capability)
    (error 'host-release-reference! "takes a capability reference"))
  (release-host-unit! m
    (lambda ()
      (when (ref-released? capability)
        (error 'host-release-reference! "capability already released"))
      (check/host (glowcap_host_ref_release
                   (host-ptr m) (make-GlowcapReference (ref-id capability)) 1))
      ;; FFI success spends this occurrence even if draining its effects
      ;; fails. Publish that fact under the same lock as the FFI release.
      (define token (hash-ref ref-gc-tokens capability #f))
      (when token (set-box! token #f))
      (set-ref-released?! capability #t)))
  (void))

;; Release up to `limit` tokens from the front of the Host-owned FIFO. The pending
;; box advances in the same atomic section that commits one FFI release, so a kill
;; cannot repeat it, and a refusal preserves the exact token and tail in front of
;; capabilities collected concurrently.
(define (release-pending! pending release-one #:limit [limit +inf.0])
  (let loop ([released 0])
    (define remaining (unbox pending))
    (unless (or (null? remaining) (>= released limit))
      (call-as-atomic
       (lambda ()
         (release-one (car remaining))
         (set-box! pending (cdr remaining))))
      (loop (add1 released)))))

;; Whether a Host owner must make another GC drain pass. The driver loop checks
;; this after snapshotting Host progress, so an enqueue immediately before the
;; wait cannot be lost.
(define (host-gc-pending? m)
  (define gs (hash-ref gc-states m #f))
  (and gs
       (or (pair? (unbox (gc-state-queued gs)))
           (pair? (unbox (gc-state-pending gs))))))

;; Move every queued token into the Host-owned FIFO.
(define (collect-queued! gs)
  (call-as-atomic
   (lambda ()
     (define queued (gc-state-queued gs))
     (define pending (gc-state-pending gs))
     (unless (null? (unbox queued))
       (set-box! pending (append (unbox pending) (reverse (unbox queued))))
       (set-box! queued '())))))

;; Drain the parked GC releases on the calling Host-owner thread: one release
;; delta per reclaimed token, then flush. Called at every session verb head, so
;; a sibling can drain a release after the arrival session has closed.
(define (drain-host-gc! m)
  (define gs (hash-ref gc-states m #f))
  (when (and gs (host-gc-pending? m))
    (with-host-drain m (lambda () (release-gc-section! m gs))
                     #:allow-released? #t)))

;; Release up to SECTION-ITEMS tokens in the caller's atomic section, and continue
;; in another one while tokens remain. A collection may queue thousands at once.
(define (release-gc-section! m gs)
  (define pending (gc-state-pending gs))
  (collect-queued! gs)
  (cond
    [(unbox (host-released? m))
     ;; Host teardown already retired every retain; settle the surviving
     ;; binding queue as a successful no-op.
     (set-box! pending '())
     no-drain-effects]
    [(null? (unbox pending)) no-drain-effects]
    [else
     (release-pending!
      pending
      #:limit SECTION-ITEMS
      (lambda (release)
        (case (car release)
          [(ref)
           (check/host
            (glowcap_host_ref_release
             (host-ptr m) (make-GlowcapReference (cdr release)) 1))]
          [(vow)
           (check/host (glowcap_host_vow_release (host-ptr m) (cdr release)))
           (hash-remove! (host-vows m) (cdr release))]
          [else (error 'drain-host-gc! "unknown release kind: ~a" (car release))])))
     (merge-drain-effects
      (drain-host-actions! m)
      (if (null? (unbox pending))
          no-drain-effects
          (continue-drain m (lambda (_prepared) (release-gc-section! m gs)))))]))

(define (drain-gc! c)
  (drain-host-gc! (session-host c)))

(set-box! host-gc-retire-hook retire-host-gc!)

(module+ test
  (require rackunit)
  (define pending (box '((ref . 11) (ref . 12) (ref . 13))))
  (define refusal (exn:fail "release refused" (current-continuation-marks)))
  (define attempted '())
  (check-exn
   (lambda (raised) (eq? raised refusal))
   (lambda ()
     (release-pending!
      pending
      (lambda (release)
        (set! attempted (cons release attempted))
        (when (= (cdr release) 12) (raise refusal))))))
  (check-equal? (reverse attempted) '((ref . 11) (ref . 12)))
  (check-equal? (unbox pending) '((ref . 12) (ref . 13)))

  ;; An interrupt requested during FFI release may escape only after its
  ;; queue token is consumed. Otherwise the next drain repeats that release.
  (define interrupted (box '((ref . 21) (ref . 22))))
  (define committed '())
  (check-exn
   exn:break?
   (lambda ()
     (release-pending! interrupted
                       (lambda (unit)
                         (set! committed (cons unit committed))
                         (when (= (cdr unit) 21) (break-thread (current-thread)))))
     ;; Delivery may be delayed until the next break-enabled wait. Which
     ;; prefix completed does not matter; no committed unit may remain queued.
     (sync/enable-break never-evt)))
  (check-equal? (append (reverse committed) (unbox interrupted)) '((ref . 21) (ref . 22)))
  (release-pending! interrupted (lambda (unit) (set! committed (cons unit committed))))
  (check-equal? (reverse committed) '((ref . 21) (ref . 22)))
  (check-equal? (unbox interrupted) '())

  (define retired (make-gc-state))
  (set-box! (gc-state-retired? retired) #t)
  (check-false
   (queue-release! (make-weak-box #f) retired (cons 'ref 21)))
  (check-equal? (unbox (gc-state-queued retired)) '()))
