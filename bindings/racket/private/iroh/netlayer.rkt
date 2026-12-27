#lang racket/base
;; The FFI iroh endpoint and its fallible C-ABI operations. This module owns
;; the archive-specific handle, configuration, dial admission, and package
;; lease. The parent `iroh.rkt` owns readiness scheduling and application-facing
;; composition; it never duplicates these lifecycle rules.

(require (only-in ffi/unsafe register-finalizer)
         ffi/unsafe/atomic
         racket/random
         "../constants.rkt"
         "../ffi-iroh.rkt"
         (only-in "../finalizer-diagnostics.rkt" run-ffi-finalizer!)
         "../seam.rkt"
         (only-in "../turn.rkt" call-waiting))

(provide (struct-out iroh-config)
         (struct-out iroh-netlayer)
         make-iroh-config
         check/iroh
         iroh-netlayer-new
         iroh-netlayer-node-id
         iroh-netlayer-direct-addresses
         iroh-connect-starter
         iroh-netlayer-finish-connect
         iroh-netlayer-release!)

;; The diagnostic slot belongs to the iroh archive, not the core archive.
(define (iroh-last-error) (read-last-error (iroh-fn 'last-error)))
(define (check/iroh code) (check-with code iroh-last-error))

;; Every constructor owns exactly one reference. A registered provider
;; retains its own, so only the last release may shut down the endpoint.
(struct iroh-netlayer (handle) #:mutable)

(define (iroh-netlayer-release! netlayer)
  (define release (iroh-fn 'netlayer-release))
  (call-as-atomic
   (lambda ()
     (define handle (iroh-netlayer-handle netlayer))
     (when handle
       (define result (release handle))
       (when (release-result-consumed? result)
         (set-iroh-netlayer-handle! netlayer #f))
       (check/iroh (release-result-code result))))))

;; Reachability is mandatory. False timeout/worker values select the provider's
;; documented defaults and are projected as zero at the C boundary.
(struct iroh-config (reachability connect-timeout-ms idle-timeout-ms worker-threads)
  #:transparent)

(define (make-iroh-config reachability
                          #:connect-timeout-ms [connect-timeout-ms #f]
                          #:idle-timeout-ms [idle-timeout-ms #f]
                          #:worker-threads [worker-threads #f])
  (iroh-config reachability connect-timeout-ms idle-timeout-ms worker-threads))

(define (iroh-netlayer-new config [seed #f])
  (define seed* (or seed (crypto-random-bytes 32)))
  (define c-config
    (make-GlowcapIrohConfig
     (iroh-config-reachability config)
     (or (iroh-config-connect-timeout-ms config) 0)
     (or (iroh-config-idle-timeout-ms config) 0)
     (or (iroh-config-worker-threads config) 0)))
  ;; The handle gets its fallback owner in the section that creates it, so a
  ;; caller killed before it adopts the endpoint leaves one collection releases.
  (define made
    (call-waiting
     'iroh
     (lambda ()
       ;; Resolved before the section, because the first use loads the archive
       ;; and that can wait.
       (define new (iroh-fn 'netlayer-new))
       (call-as-atomic
        (lambda ()
          (define-values (rc handle) (new (pin-immobile seed*) (bytes-length seed*) c-config))
          (define netlayer (and (= rc OK) (iroh-netlayer handle)))
          (when netlayer (register-finalizer netlayer finalize-netlayer!))
          (cons rc netlayer))))))
  (check/iroh (car made))
  (values (cdr made) seed*))

;; Collection has no caller, so a refused release is recorded and never raised.
(define (finalize-netlayer! netlayer)
  (run-ffi-finalizer! "iroh-netlayer.finalize"
                      (lambda () (iroh-netlayer-release! netlayer))
                      #:layer 'transport))

(define (iroh-netlayer-node-id netlayer)
  (define buffer (make-bytes IROH-NODE-ID-BYTES))
  (define-values (rc len)
    ((iroh-fn 'netlayer-node-id) (iroh-netlayer-handle netlayer) buffer IROH-NODE-ID-BYTES))
  (check/iroh rc)
  (bytes->string/utf-8 (subbytes buffer 0 len)))

(define (iroh-netlayer-direct-addresses netlayer)
  (define-values (probe-rc probe-len)
    ((iroh-fn 'netlayer-direct-addrs)
     (iroh-netlayer-handle netlayer) #f 0))
  (define (read-direct-addresses capacity)
    (let loop ([capacity capacity])
      (define buffer (make-bytes capacity))
      (define-values (rc len)
        ((iroh-fn 'netlayer-direct-addrs)
         (iroh-netlayer-handle netlayer) buffer capacity))
      (cond
        [(and (= rc ERR-BUFFER-TOO-SMALL) (> len capacity))
         (loop len)]
        [else
         (check/iroh rc)
         (bytes->string/utf-8 (subbytes buffer 0 len))])))
  (cond
    [(= probe-rc ERR-BUFFER-TOO-SMALL)
     (read-direct-addresses probe-len)]
    [else
     (check/iroh probe-rc)
     (if (zero? probe-len)
         ""
         (read-direct-addresses probe-len))]))

;; Marshal a dial's target and answer the procedure that starts it. The start
;; allocates nothing and answers its result code unchecked, so the readiness
;; loop runs it inside the atomic section that admits the dial. Finish owns the
;; resulting connection handle.
(define (iroh-connect-starter node-id hints)
  (define node-bytes (string->bytes/utf-8 node-id))
  (define hint-bytes (string->bytes/utf-8 hints))
  (define node-buffer (pin-immobile node-bytes))
  (define hint-buffer (pin-immobile hint-bytes))
  (define start (iroh-fn 'netlayer-start-connect))
  (lambda (netlayer request-id)
    (start (iroh-netlayer-handle netlayer)
           request-id
           node-buffer
           (bytes-length node-bytes)
           hint-buffer
           (bytes-length hint-bytes))))

(define (iroh-netlayer-finish-connect netlayer request-id)
  (define-values (rc conn)
    ((iroh-fn 'netlayer-finish-connect)
     (iroh-netlayer-handle netlayer) request-id))
  (check/iroh rc)
  conn)
