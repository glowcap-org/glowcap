#lang racket/base
;; One projection of the driver's event and deterministic barrier failures.
;; FFI code owns lifecycle policy; this leaf copies borrowed names and
;; carries the first counted consequence in Racket's existing typed exception.

(require ffi/unsafe
         "constants.rkt"
         "ffi-driver.rkt"
         "ffi-shared.rkt"
         "errors.rkt"
         "carrier-failure.rkt"
         "value.rkt")

(provide (all-defined-out))

;; The driver archive's own thread-local last-error slot, symbol-disjoint from
;; the `glowcap_host_*` family's even though one library carries both.
(define (driver-last-error) (read-last-error glowcap_driver_last_error))

;; The driver archive's typed cause for the call that just failed.
(define (driver-last-error-cause)
  (define raw (make-GlowcapBreakCause 0 0 0))
  (glowcap_driver_last_error_cause raw)
  (define fields (break-cause-fields<-c raw))
  (or (apply break-cause-from-fields fields) fields))

(define (check/driver code) (check-with code driver-last-error driver-last-error-cause))

;; Marks a refusal produced by the loop drive itself, separating it from a
;; per-session effect that the shared drain may safely classify and continue.
(struct exn:fail:loop-drive exn:fail:glowcap ())

(define (raise-loop-drive error)
  (raise
   (exn:fail:loop-drive
    (exn-message error)
    (exn-continuation-marks error)
    (exn:fail:glowcap-code error)
    (exn:fail:glowcap-abort error)
    (exn:fail:glowcap-carrier-failure error)
    (exn:fail:glowcap-secondary-code error)
    (exn:fail:glowcap-secondary-name error)
    (exn:fail:glowcap-secondary-count error)
    (exn:fail:glowcap-cause error))))

(struct driver-failure
  (primary-result primary-name secondary-result secondary-count secondary-name carrier-failure)
  #:transparent)

(define (driver-failure-text ptr len field)
  (cond
    [(zero? len) ""]
    [(not ptr)
     (raise-glowcap 'driver ERR-INTERNAL "returned null ~a with nonzero length" field)]
    [else
     (with-handlers ([exn:fail?
                      (lambda (_)
                        (raise-glowcap 'driver ERR-INTERNAL "returned non-UTF-8 ~a" field))])
       (bytes->string/utf-8 (bytes<-c ptr len)))]))

(define (decode-driver-failure who code primary primary-ptr primary-len
                               secondary secondary-ptr secondary-len count carrier)
  (define problem
    (driver-failure-problem code primary (positive? primary-len)
                            secondary count (positive? secondary-len) carrier))
  (when problem (raise-glowcap who ERR-INTERNAL "~a" problem))
  (and (not (= code OK))
       (driver-failure
        primary (driver-failure-text primary-ptr primary-len "primary failure name")
        secondary count (driver-failure-text secondary-ptr secondary-len "secondary failure name")
        carrier)))

(define (driver-failure<-event ev)
  (define primary (GlowcapDriverEvent-primary-result ev))
  (define failure
    (decode-driver-failure
     'driver-event primary primary
     (GlowcapDriverEvent-primary-name ev) (GlowcapDriverEvent-primary-name-len ev)
     (GlowcapDriverEvent-secondary-result ev)
     (GlowcapDriverEvent-secondary-name ev) (GlowcapDriverEvent-secondary-name-len ev)
     (GlowcapDriverEvent-secondary-count ev)
     (decode-carrier-failure
      (GlowcapDriverEvent-carrier-phase ev)
      (GlowcapDriverEvent-carrier-detail-flags ev)
      (GlowcapDriverEvent-carrier-verification-flags ev)
      (GlowcapDriverEvent-carrier-peer-alert ev)
      (GlowcapDriverEvent-carrier-engine-code ev))))
  (when (and (not failure) (not (= (GlowcapDriverEvent-kind ev) DRIVER-EVENT-SESSION-CLOSED)))
    (raise-glowcap 'driver-event ERR-INTERNAL "failure event without a failure"))
  failure)

(define (driver-failure-exn who failure abort)
  (make-glowcap-error (driver-failure-primary-result failure) (string-append
    (format "~a failed" who)
    (if (string=? (driver-failure-primary-name failure) "")
        ""
        (format ": ~a" (driver-failure-primary-name failure)))
    (if abort
        (format " [~a~a: ~a]" (abort-info-domain abort)
                (if (abort-info-kind abort) (format " ~a" (abort-info-kind abort)) "")
                (abort-info-message abort))
        ""))
      #:abort abort
      #:carrier-failure (driver-failure-carrier-failure failure)
      #:secondary-code (and (positive? (driver-failure-secondary-count failure))
        (driver-failure-secondary-result failure))
      #:secondary-name (and (positive? (driver-failure-secondary-count failure))
        (driver-failure-secondary-name failure))
      #:secondary-count (driver-failure-secondary-count failure)))

(define (fresh-driver-failure)
  (make-GlowcapDriverFailure
   DRIVER-FAILURE-ABI-VERSION (ctype-sizeof _GlowcapDriverFailure)
   OK OK 0 0 0 0 0 0 #f 0 #f 0))

;; Call one provider/install or release barrier. The returned code remains the
;; ownership-commit authority; `failure` is #f only for a consistent success.
(define (call/driver-failure who proc #:result-code [result-code values])
  (define raw (fresh-driver-failure))
  (define result (proc raw))
  (define code (result-code result))
  (with-handlers ([exn:fail:glowcap? (lambda (error) (values result error))])
    (define failure
      (decode-driver-failure
       who code (GlowcapDriverFailure-primary-result raw)
       (GlowcapDriverFailure-primary-name raw) (GlowcapDriverFailure-primary-name-len raw)
       (GlowcapDriverFailure-secondary-result raw)
       (GlowcapDriverFailure-secondary-name raw) (GlowcapDriverFailure-secondary-name-len raw)
       (GlowcapDriverFailure-secondary-count raw)
       (decode-carrier-failure
        (GlowcapDriverFailure-carrier-phase raw)
        (GlowcapDriverFailure-carrier-detail-flags raw)
        (GlowcapDriverFailure-carrier-verification-flags raw)
        (GlowcapDriverFailure-carrier-peer-alert raw)
        (GlowcapDriverFailure-carrier-engine-code raw))))
    (values result (and failure (driver-failure-exn who failure #f)))))

(define (close-driver-listener! handle listener)
  (define-values (code failure)
    (call/driver-failure
     'driver-listener-close
     (lambda (out) (glowcap_driver_listener_close handle listener out))
     #:result-code (lambda (rc) (if (= rc WOULD-BLOCK) OK rc))))
  (when failure (raise failure))
  (not (= code WOULD-BLOCK)))

(module+ test
  (require rackunit)
  (define event (ptr-ref (make-bytes (ctype-sizeof _GlowcapDriverEvent)) _GlowcapDriverEvent))
  (set-GlowcapDriverEvent-kind! event DRIVER-EVENT-OPEN-FAILED)
  (check-exn exn:fail:glowcap? (lambda () (driver-failure<-event event)))
  (set-GlowcapDriverEvent-kind! event DRIVER-EVENT-SESSION-CLOSED)
  (check-false (driver-failure<-event event))
  (set-GlowcapDriverEvent-secondary-count! event 1)
  (check-exn exn:fail:glowcap? (lambda () (driver-failure<-event event)))
  (for ([result (in-list (list OK ERR-IO (- ERR-IO)))])
    (define-values (observed problem)
      (call/driver-failure
       'release
       (lambda (out)
         (set-GlowcapDriverFailure-secondary-count! out 1)
         result)
       #:result-code release-result-code))
    (check-equal? observed result)
    (check-equal? (exn:fail:glowcap-code problem) ERR-INTERNAL))
  ;; Presence comes from the ABI flag even when the value is zero.
  (define alert-only
    (decode-carrier-failure CARRIER-PHASE-CONNECT CARRIER-DETAIL-PEER-ALERT 0 0 0))
  (check-equal? (carrier-failure-peer-alert alert-only) 0)
  (check-false (carrier-failure-engine-code alert-only))
  (check-exn exn:fail:glowcap?
             (lambda () (decode-carrier-failure CARRIER-PHASE-CONNECT 0 0 1 0)))
  (define primary-bytes #"ProviderConfigurationConflict")
  (define secondary-bytes #"PackageReleaseFailed")
  (define primary (pin-immobile primary-bytes))
  (define secondary (pin-immobile secondary-bytes))
  (define-values (code failure)
    (call/driver-failure
     'install
     (lambda (out)
       (set-GlowcapDriverFailure-primary-result! out ERR-INVALID-ARGUMENT)
       (set-GlowcapDriverFailure-primary-name! out primary)
       (set-GlowcapDriverFailure-primary-name-len! out (bytes-length primary-bytes))
       (set-GlowcapDriverFailure-secondary-result! out ERR-IO)
       (set-GlowcapDriverFailure-secondary-count! out 3)
       (set-GlowcapDriverFailure-secondary-name! out secondary)
       (set-GlowcapDriverFailure-secondary-name-len! out (bytes-length secondary-bytes))
       (set-GlowcapDriverFailure-carrier-phase! out CARRIER-PHASE-SECURE-HANDSHAKE)
       (set-GlowcapDriverFailure-carrier-detail-flags!
        out (bitwise-ior CARRIER-DETAIL-PEER-ALERT CARRIER-DETAIL-ENGINE-CODE))
       (set-GlowcapDriverFailure-carrier-verification-flags! out #x21)
       (set-GlowcapDriverFailure-carrier-peer-alert! out 42)
       (set-GlowcapDriverFailure-carrier-engine-code! out (- #x2700))
       ERR-INVALID-ARGUMENT)))
  (check-equal? code ERR-INVALID-ARGUMENT)
  (check-equal? (exn:fail:glowcap-code failure) ERR-INVALID-ARGUMENT)
  (check-true (regexp-match? #rx"ProviderConfigurationConflict" (exn-message failure)))
  (check-equal? (exn:fail:glowcap-secondary-code failure) ERR-IO)
  (check-equal? (exn:fail:glowcap-secondary-name failure) "PackageReleaseFailed")
  (check-equal? (exn:fail:glowcap-secondary-count failure) 3)
  (check-equal? (carrier-failure-phase (exn:fail:glowcap-carrier-failure failure))
                'secure-handshake)
  (check-equal? (carrier-failure-peer-alert (exn:fail:glowcap-carrier-failure failure)) 42)
  (check-equal? (carrier-failure-engine-code (exn:fail:glowcap-carrier-failure failure)) (- #x2700)))
