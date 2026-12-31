#lang racket/base
;; Internal: the limits an embedder sets on a Host. Each call reaches the one
;; C verb that owns the rule, and checks here only that a value fits its C
;; field.

(require ffi/unsafe
         "../constants.rkt"
         "../ffi-shared.rkt"
         "../ffi-host.rkt"
         "../errors.rkt"
         "state.rkt")

(provide host-set-session-limits! host-set-ingress-limits!
         host-set-memory-limit! host-set-memory-patience! host-set-memory-session-floor!
         host-memory-allocated host-memory-limit host-least-memory-limit host-memory-standing
         machine-memory-share)

;; Selective limits copied into peers minted after this call. Zero leaves a
;; field unchanged. Durable sent answers stay separate from transient flow,
;; and max-sessions is the Host-wide cap on live sessions.
(define (host-set-session-limits! m
                                  #:max-frame-bytes [max-frame-bytes 0]
                                  #:queue-cap [queue-cap 0]
                                  #:outbound-high-water-bytes [outbound-high-water-bytes 0]
                                  #:max-retained-sent-answer-bytes [max-retained-sent-answer-bytes 0]
                                  #:max-sessions [max-sessions 0])
  (define size-max (sub1 (expt 2 (* 8 (ctype-sizeof _size)))))
  (for ([name (in-list '(max-frame-bytes queue-cap outbound-high-water-bytes
                                      max-retained-sent-answer-bytes max-sessions))]
        [value (in-list (list max-frame-bytes queue-cap outbound-high-water-bytes
                              max-retained-sent-answer-bytes max-sessions))])
    (unless (and (exact-nonnegative-integer? value) (<= value size-max))
      (raise-glowcap 'host-set-session-limits! ERR-INVALID-ARGUMENT
                     (format "#:~a exceeds this target's supported range" name))))
  (when (> max-retained-sent-answer-bytes #xffffffff)
    (raise-glowcap 'host-set-session-limits! ERR-INVALID-ARGUMENT
                   "#:max-retained-sent-answer-bytes exceeds uint32 capacity"))
  (define options
    (make-GlowcapSessionLimitOptions
     SESSION-LIMIT-OPTIONS-ABI-VERSION
     (ctype-sizeof _GlowcapSessionLimitOptions)
     max-frame-bytes queue-cap outbound-high-water-bytes
     max-retained-sent-answer-bytes max-sessions))
  (call-with-host m
    (lambda ()
      (check/host (glowcap_host_set_session_limits (host-ptr m) options)))))

;; Bootstrap queue bounds include message spines and rows, with no eager backing.
(define (host-set-ingress-limits! m #:max-pending-turns turns
                                  #:max-pending-bytes bytes #:max-chunk-bytes chunk)
  (for ([value (in-list (list turns bytes chunk))])
    (unless (and (exact-positive-integer? value) (<= value #xffffffff))
      (raise-glowcap 'host-set-ingress-limits! ERR-INVALID-ARGUMENT
                     "ingress limits must be positive uint32 integers")))
  (call-with-host m
    (lambda ()
      (check/host (glowcap_host_set_ingress_limits (host-ptr m) turns bytes chunk)))))

;; Limit the memory the Host allocates to `limit` bytes, or remove the limit
;; with #f. The limit must cover current use and leave room to process
;; releases. Near the limit, new calls wait while earlier releases and
;; answers get through. If a read or sealed write still needs memory after
;; the wait, the Host can close one session. It weighs memory held, stalled
;; output and the work a close would interrupt.
(define (host-set-memory-limit! m limit)
  (unless (or (not limit) (and (exact-positive-integer? limit) (<= limit #xffffffffffffffff)))
    (raise-glowcap 'host-set-memory-limit! ERR-INVALID-ARGUMENT
                   "a memory limit is a positive uint64 integer, or #f for none"))
  (call-with-host m
    (lambda ()
      (check/host (glowcap_host_set_memory_limit (host-ptr m) (or limit 0)))))
  ;; Room is progress for input the Host held, and no caller waits on it.
  (host-bump-progress! m))

;; Set how long a partner's input may stay refused for memory before the Host
;; can close a session, in milliseconds. The default is five
;; seconds. A long wait keeps every session and serves calls late. A short one
;; ends a session sooner, so the others are served sooner. Zero is refused. A change
;; applies to input that already waits.
(define (host-set-memory-patience! m patience-ms)
  (unless (and (exact-positive-integer? patience-ms) (<= patience-ms #xffffffff))
    (raise-glowcap 'host-set-memory-patience! ERR-INVALID-ARGUMENT
                   "memory patience is a positive uint32 count of milliseconds"))
  (call-with-host m
    (lambda ()
      (check/host (glowcap_host_set_memory_patience (host-ptr m) patience-ms))
      (define alarm (unbox (host-memory-alarm m)))
      (when alarm (semaphore-post (memory-alarm-wake alarm)))
      (when (host-loop-of m) (host-bump-progress! m)))))

;; Set how many bytes a session may hold and still have its new calls read while the Host
;; refuses new work for memory. Such a call is read when it and a reply as large as a
;; frame fit below the room the Host keeps for work that frees memory, so one session
;; that fills the Host does not make a quiet one wait. Input a session has waiting does
;; not count. The default of zero gives no session that room.
(define (host-set-memory-session-floor! m floor-bytes)
  (unless (and (exact-nonnegative-integer? floor-bytes) (<= floor-bytes #xffffffff))
    (raise-glowcap 'host-set-memory-session-floor! ERR-INVALID-ARGUMENT
                   "a session floor is a uint32 count of bytes"))
  (call-with-host m
    (lambda ()
      (check/host (glowcap_host_set_memory_session_floor (host-ptr m) floor-bytes))))
  ;; A higher floor is progress for input the Host held, and no caller waits on it.
  (host-bump-progress! m))

(define (host-memory m)
  (call-with-host m
    (lambda ()
      (define-values (rc allocated limit least) (glowcap_host_memory (host-ptr m)))
      (check/host rc)
      (values allocated limit least))))

;; The bytes that `percent` hundredths of this machine's memory is. On Linux a
;; control group limit smaller than the machine counts in its place, so a
;; container reads its own limit. Pass the result to host-set-memory-limit!
;; once, when the Host starts. A store's record cache and what the application
;; allocates are outside a Host's count, so choose a share that leaves them
;; room.
(define (machine-memory-share percent)
  (unless (and (exact-positive-integer? percent) (<= percent 100))
    (raise-glowcap 'machine-memory-share ERR-INVALID-ARGUMENT
                   "a memory share is a whole number from 1 to 100"))
  (define-values (rc bytes) (glowcap_host_machine_memory_share percent))
  (check/host rc)
  bytes)

;; Where the Host stands against its memory limit, as four values: whether
;; it refuses new work, the sessions that wait for memory now to be read or to send, and
;; the sessions it has refused as they opened and ended to give memory back.
(define (host-memory-standing m)
  (call-with-host m
    (lambda ()
      (define-values (rc refusing held refused ended) (glowcap_host_memory_standing (host-ptr m)))
      (check/host rc)
      (values (not (zero? refusing)) held refused ended))))

;; The bytes the Host and its sessions hold now.
(define (host-memory-allocated m)
  (define-values (allocated _limit _least) (host-memory m))
  allocated)

;; The Host's memory limit in bytes, or #f when it has none.
(define (host-memory-limit m)
  (define-values (_allocated limit _least) (host-memory m))
  (and (positive? limit) limit))

;; The least limit host-set-memory-limit! takes now: what the Host has
;; allocated, and no less than the room its largest frame needs.
(define (host-least-memory-limit m)
  (define-values (_allocated _limit least) (host-memory m))
  least)
