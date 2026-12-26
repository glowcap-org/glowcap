#lang racket/base
;; Internal: distributed GC (ADR-0025), opt-in and off by default. Owns
;; `session-with-gc!` / recursive value tracking / `drain-gc!`, the weak per-Host
;; state table, the finalizer park, and the Host release verbs for references,
;; vows, and deferred answers. Session keeps CapTP verbs that call these.

(require data/queue
         ffi/unsafe
         ffi/unsafe/atomic
         racket/match
         "constants.rkt"
         "ffi-host.rkt"
         "errors.rkt"
         "value.rkt"
         (only-in "abi-value.rkt" ref->c args<-c)
         "vat.rkt"
         "host/state.rkt"
         "action.rkt"
         (only-in "promise.rkt" session-vow? retain-vow-id)
         "pump.rkt"
         (only-in "turn.rkt" inside-turn?)
         "session/state.rkt")

;; Session state supplies `session-host`; pump owns the shared drain helpers.

(provide session-with-gc!
         session-gc-enabled?
         session-release!
         adopt-host-reference
         host-retain-reference
         host-release-reference!
         release-vow-unit!
         release-retain!
         track-vow!
         park-vow-release!
         release-resolver!
         read-turn-arguments
         track-host-argument!
         discard-host-argument!
         drain-gc!
         drain-host-gc!
         host-gc-pending?
         release-kept!)

;; A Host with an opted-in connection carries a gc-state in this weak table.
;; A projected ref may be homed on a sibling session and outlive the session
;; through which it arrived, so the finalizer queue follows Host authority.
(define gc-states (make-weak-hasheq))
;; Opt-in remains per session even though the resulting finalizer state is Host-owned.
(define gc-enabled-connections (make-weak-hasheq))
;; Finalizer disarm tickets are binding state, not part of capability equality.
(define ref-gc-tokens (make-weak-hasheq))

;; Fresh releases wake the Host. Refusals wait for a retry tick or another
;; drain. All queue mutations occur in atomic sections. A retired state
;; discards both queues without walking a backlog held by late finalizers.
;; One weak link per queue. A finalizer captures only the queue and its ticket.
(struct gc-state (owner [queued #:mutable] [kept #:mutable] [retired? #:mutable]))

(define (host-gc-state m)
  (hash-ref! gc-states m (lambda () (gc-state (make-weak-box m) (make-queue) (make-queue) #f))))

;; Finalizers only enqueue and wake the Host owner, in one atomic section. Answers
;; whether the queue took the releases.
(define (enqueue-releases! gs releases)
  (call-as-atomic
   (lambda ()
     (define queued (gc-state-queued gs))
     (and (pair? releases)
          (not (gc-state-retired? gs))
          (let ()
            (for ([release (in-list releases)])
              (enqueue! queued release))
            (define m (weak-box-value (gc-state-owner gs)))
            (when m (host-bump-progress! m))
            #t)))))

(define (queue-release! gs release)
  (enqueue-releases! gs (list release)))

(define (retire-host-gc! m)
  (define gs (hash-ref gc-states m #f))
  (when gs
    (call-as-atomic
     (lambda ()
       (set-gc-state-retired?! gs #t)
       (set-gc-state-kept! gs (make-queue))
       (set-gc-state-queued! gs (make-queue))))
    (hash-remove! gc-states m)))

;; Opt this session into distributed GC (ADR-0025), off by default. Once on,
;; every capability occurrence projected through fetch, a fulfilled far
;; operation, or a delivered argument releases its Host retain when Racket's
;; collector reclaims it, so the partner can release the matching export.
;; Collection follows the collector's schedule; once parked, every release
;; remains owned until FFI commit. Fresh and cached session-enliven results
;; each own an application retain. Spawn, publish and publication lookup
;; each return an owned reference regardless of the session's opt-in.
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

(define (track-host-ref! gs capability)
  (when (ref? capability)
    (define id (ref-id capability))
    (define prior (hash-ref ref-gc-tokens capability #f))
    (when prior (set-box! prior #f))
    (define armed (box #t))
    (hash-set! ref-gc-tokens capability armed)
    (register-finalizer capability
                        (lambda (_)
                          (when (unbox armed)
                            (queue-release! gs (cons 'ref id))))))
  capability)

;; Every public far-vow handle owns one FFI Host vow independently of the
;; opt-in capability GC policy. Its finalizer parks only the id; the Host loop
;; performs the release and publishes op:gc-answers. Spending `armed` and queuing
;; the release are one atomic section, so the vow never counts as released unheard.
(define (queue-vow-release! gs id armed)
  (call-as-atomic
   (lambda ()
     (when (and armed (unbox armed))
       (set-box! armed #f)
       (queue-release! gs (cons 'vow id))))))

(define (park-vow-release! m id armed)
  (queue-vow-release! (host-gc-state m) id armed))

(define (track-vow! m vow id armed take-unobserved!)
  (define gs (host-gc-state m))
  (register-finalizer vow
                      (lambda (unreachable)
                        (define outcome (take-unobserved! unreachable))
                        (when outcome (queue-argument! gs (cdr outcome)))
                        (queue-vow-release! gs id armed))))

(define (read-turn-arguments arriving ptr count)
  (cond
    [(or (zero? count) (not (session-gc-enabled? arriving))) (args<-c ptr count)]
    [else
     (define gs (host-gc-state (session-host arriving)))
     ;; A failed registration still owes the suffix of the transferred tree.
     (define failure #f)
     (define (project id)
       (define ref (make-ref/internal id))
       (unless failure
         (with-handlers ([raised-failure? (lambda (e) (set! failure (box e)))])
           (track-host-ref! gs ref)))
       ref)
     (define args (args<-c ptr count project))
     (when failure
       (queue-argument! gs args)
       (raise (unbox failure)))
     args]))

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
  (define gs (host-gc-state m))
  (for-each-ref value (lambda (capability) (track-host-ref! gs capability)))
  value)

;; The projection belongs to the binding until the first successful return
;; or listener handoff. Queue one release for each unexposed occurrence.
(define (discard-host-argument! m value)
  (define gs (hash-ref gc-states m #f))
  (when gs (queue-argument! gs value)))

(define (queue-argument! gs value)
  (define releases '())
  (for-each-ref value
                (lambda (capability)
                  (define prior (hash-ref ref-gc-tokens capability #f))
                  (when prior (set-box! prior #f))
                  (set! releases (cons (cons 'ref (ref-id capability)) releases))))
  (enqueue-releases! gs (reverse releases)))

;; Release one vow on the thread that is done with it. It goes through the queue, so one
;; the Host has no memory for is tried again, and one released inside a turn waits for
;; that turn to end. The vow is spent either way, so the Host owns any later failure.
(define (release-vow-unit! m id armed)
  (park-vow-release! m id armed)
  (drain-parked! m))

;; Give up a deferred answer, whose caller hears `reason`. It goes through the same queue,
;; so the Host owns any later failure.
(define (release-resolver! m id reason)
  (queue-release! (host-gc-state m)
                  (list 'resolver id (string->bytes/utf-8 reason)))
  (drain-parked! m))

(define (drain-parked! m)
  (with-handlers ([raised-failure? (lambda (failure) (void (record-host-runtime-failure! m failure)))])
    (drain-host-gc! m)
    (void)))

;; The library's end of a deferred answer. A test replaces it with one that is refused.
(define host-resolver-abandon (box glowcap_host_resolver_abandon))

;; Give back one retain, which nothing owns afterwards. One the Host has no memory for is
;; kept for its retry timer. The caller holds the Host lock.
(define (release-retain! m id)
  (call-as-atomic
   (lambda ()
     (unless (host-release-done? m (release-reference m id))
       (enqueue! (gc-state-kept (host-gc-state m)) (cons 'ref id))
       (retry-later! m)))))

;; The library's release of a reference. A test replaces it with one that is refused.
(define host-ref-release (box glowcap_host_ref_release))

(define (release-reference m id)
  ((unbox host-ref-release) (host-ptr m) (make-GlowcapReference id) 1))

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
(define (adopt-host-reference m id [install! void])
  (define gs (host-gc-state m))
  (define projected #f)
  (with-handlers ([(lambda (_) #t)
                   (lambda (failure)
                     (when projected
                       (define token (hash-ref ref-gc-tokens projected #f))
                       (when token (set-box! token #f)))
                     (queue-release! gs (cons 'ref id))
                     (raise failure))])
    (install!)
    (set! projected (make-ref/internal id))
    (track-host-ref! gs projected)))

;; An explicit refusal leaves the occurrence with the caller. A failure
;; after consumption belongs to the Host, even if the following drain fails.
(define (session-release! c capability)
  (host-release-reference! (session-host c) capability))

(define (host-release-reference! m capability)
  (unless (ref? capability)
    (error 'host-release-reference! "takes a capability reference"))
  (define spent? #f)
  (with-handlers ([raised-failure?
                   (lambda (failure)
                     (unless spent? (raise failure))
                     (void (record-host-runtime-failure! m failure)))])
    (with-host-drain m
      (lambda ()
        (when (ref-released? capability)
          (error 'host-release-reference! "capability already released"))
        (spend-reference! m capability)
        (set! spent? #t)
        (drain-host-actions! m))))
  (void))

;; Release the occurrence `capability` owns.
;; The release and the token it spends share the caller's atomic section, so neither a
;; break nor a kill separates them.
(define (spend-reference! m capability)
  ;; The C call can run a behavior before returning.
  (set-ref-released?! capability #t)
  (define rc (release-reference m (ref-id capability)))
  (unless (release-result-consumed? rc)
    (set-ref-released?! capability #f)
    (check/host rc))
  (define token (hash-ref ref-gc-tokens capability #f))
  (when token (set-box! token #f))
  (host-record-release! m rc))

;; Each completed release and its dequeue commit together. An interruption
;; cannot replay the committed prefix or discard a later occurrence.
(define (release-pending! pending kept release-one #:limit [limit (queue-length pending)])
  (for/sum ([_ (in-range limit)] #:break (queue-empty? pending))
    (call-as-atomic
     (lambda ()
       (define unit (for/first ([item (in-queue pending)]) item))
       (define over? (release-one unit))
       (unless over? (enqueue! kept unit))
       (dequeue! pending)
       (if over? 1 0)))))

(define (host-gc-pending? m)
  (define gs (hash-ref gc-states m #f))
  (and gs (not (queue-empty? (gc-state-queued gs)))))

(define (drain-host-gc! m)
  (define gs (hash-ref gc-states m #f))
  (when (and gs (not (inside-turn?))
             (or (not (queue-empty? (gc-state-queued gs)))
                 (not (queue-empty? (gc-state-kept gs)))))
    (with-host-drain m #:allow-released? #t #:idle-silent? #t
      (lambda () (release-kept-and-queued! m gs)))))

(define (release-kept! m)
  (define gs (hash-ref gc-states m #f))
  (if (and gs (not (queue-empty? (gc-state-kept gs))))
      (release-kept-and-queued! m gs)
      no-drain-effects))

;; Snapshot counts, never the backlog. Each atomic section visits at most
;; SECTION-ITEMS entries. A new refusal goes behind the original retry batch.
(define (release-kept-and-queued! m gs)
  (define kept (gc-state-kept gs))
  (define queued (gc-state-queued gs))
  (define (attempt unit) (release-parked! m unit))
  (let section ([retries (queue-length kept)] [fresh (queue-length queued)])
    (cond
      [(or (gc-state-retired? gs) (unbox (host-released? m))) no-drain-effects]
      [else
       (define retry-count (min SECTION-ITEMS retries (queue-length kept)))
       (define fresh-count (min (- SECTION-ITEMS retry-count) fresh (queue-length queued)))
       (define released (+ (release-pending! kept kept attempt #:limit retry-count)
                           (release-pending! queued kept attempt #:limit fresh-count)))
       (define more-retries (min (- retries retry-count) (queue-length kept)))
       (define more-fresh (min (- fresh fresh-count) (queue-length queued)))
       (define more? (positive? (+ more-retries more-fresh)))
       (unless (or more? (queue-empty? kept)) (retry-later! m))
       (merge-drain-effects
        (if (zero? released)
            no-drain-effects
            (merge-drain-effects (drain-effects '() #f #t #f) (drain-host-actions! m)))
        (if more?
            (continue-drain m (lambda (_prepared) (section more-retries more-fresh)))
            no-drain-effects))])))

;; Make one parked release and return whether it is over.
(define (release-parked! m release)
  (match release
    [(cons 'ref id) (host-release-done? m (release-reference m id))]
    [(list 'resolver id reason)
     (host-release-done? m ((unbox host-resolver-abandon)
                            (host-ptr m) id (pin-immobile reason) (bytes-length reason)))]
    [(cons 'vow id)
     (define over? (host-release-done? m (glowcap_host_vow_release (host-ptr m) id)))
     (when over? (hash-remove! (host-vows m) id))
     over?]))

(define (drain-gc! c)
  (drain-host-gc! (session-host c)))

(set-box! host-gc-retire-hook retire-host-gc!)

(module+ test
  (require rackunit (only-in racket/list range))
  (define (queue-of items)
    (define q (make-queue))
    (for ([item (in-list items)]) (enqueue! q item))
    q)

  (define burst (queue-of (range (add1 SECTION-ITEMS))))
  (check-equal? (release-pending! burst burst (lambda (_) #f) #:limit SECTION-ITEMS) 0)
  (check-equal? (queue->list burst) (cons SECTION-ITEMS (range SECTION-ITEMS)))

  ;; A release the Host has no memory for is kept, and the ones behind it still run.
  (define pending (queue-of '((ref . 11) (ref . 12) (ref . 13))))
  (define kept (queue-of '()))
  (define attempted '())
  (define (attempt release)
    (set! attempted (cons (cdr release) attempted))
    (not (= (cdr release) 12)))
  (check-equal? (release-pending! pending kept attempt) 2)
  (check-equal? (reverse attempted) '(11 12 13))
  (check-equal? (queue->list pending) '())
  (check-equal? (queue->list kept) '((ref . 12)))

  ;; An interrupt requested during FFI release may escape only after its
  ;; queue token is consumed. Otherwise the next drain repeats that release.
  (define interrupted (queue-of '((ref . 21) (ref . 22))))
  (define committed '())
  (check-exn
   exn:break?
   (lambda ()
     (release-pending! interrupted kept
                       (lambda (unit)
                         (set! committed (cons unit committed))
                         (when (= (cdr unit) 21) (break-thread (current-thread)))
                         #t))
     ;; Delivery may be delayed until the next break-enabled wait. Which
     ;; prefix completed does not matter; no committed unit may remain queued.
     (sync/enable-break never-evt)))
  (check-equal? (append (reverse committed) (queue->list interrupted)) '((ref . 21) (ref . 22)))
  (release-pending! interrupted kept (lambda (unit) (set! committed (cons unit committed)) #t))
  (check-equal? (reverse committed) '((ref . 21) (ref . 22)))
  (check-equal? (queue->list interrupted) '())

  (define retired (host-gc-state #f))
  (set-gc-state-retired?! retired #t)
  (check-false
   (queue-release! retired (cons 'ref 21)))
  (check-equal? (queue->list (gc-state-queued retired)) '()))
