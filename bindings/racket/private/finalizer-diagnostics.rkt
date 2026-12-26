#lang racket/base
;; Process-surviving diagnostics for failures observed after their FFI
;; lifecycle owner has already been collected.

(require ffi/unsafe/atomic
         "constants.rkt"
         "errors.rkt"
         (only-in "lib-resolve.rkt" install-resolution-note-sink!))

(provide (struct-out failure-event)
         record-runtime-failure!
         run-ffi-finalizer!
         take-runtime-failures!)

;; `truncated-fields` holds the FAILURE-TRUNCATED-* bits of the text fields cut
;; to fit the payload bound.
(struct failure-event
  (sequence dropped-before layer scope scope-id operation-id
            primary-result secondary-result secondary-count truncated-fields
            operation primary-name primary-message secondary-name secondary-message)
  #:transparent)

(define capacity DEFAULT-FAILURE-CAPACITY)
(define payload-cap DEFAULT-FAILURE-PAYLOAD-CAP)
(define u64-max #xffffffffffffffff)
(define failures (make-vector capacity #f))
(define head 0)
(define count 0)
(define next-sequence 1)

(define (failure-name value)
  (format "~a" (or (object-name value) 'raised-value)))

(define (failure-message value)
  (if (exn? value) (exn-message value) (format "~a" value)))

(define (stable-result value)
  (if (and (exact-integer? value) (<= ERR-TIMEOUT value OK))
      value
      ERR-INTERNAL))

(define (bounded-fields fields)
  (let loop ([pending fields] [remaining payload-cap] [index 0]
             [retained '()] [flags 0])
    (cond
      [(null? pending) (values (reverse retained) flags)]
      [else
       (define encoded (string->bytes/utf-8 (car pending)))
       (define-values (text copied)
         (let loop ([copied (min remaining (bytes-length encoded))])
           (with-handlers ([exn:fail? (lambda (_) (loop (sub1 copied)))])
             (values (bytes->string/utf-8 (subbytes encoded 0 copied) #f)
                     copied))))
       (loop (cdr pending)
             (- remaining copied)
             (add1 index)
             (cons text retained)
             (if (= copied (bytes-length encoded))
                 flags
                 (bitwise-ior flags (arithmetic-shift 1 index))))])))

;; Every name and message is read and cut to size before the atomic section, so
;; the section only moves vector slots.
(define (record-runtime-failure! layer operation error)
  (define glowcap-error? (exn:fail:glowcap? error))
  (define secondary-count
    (if glowcap-error? (exn:fail:glowcap-secondary-count error) 0))
  (define secondary-result
    (if (positive? secondary-count)
        (stable-result (exn:fail:glowcap-secondary-code error))
        OK))
  (define secondary-name
    (if (positive? secondary-count)
        (exn:fail:glowcap-secondary-name error)
        ""))
  (define primary-result
    (if glowcap-error? (stable-result (exn:fail:glowcap-code error)) ERR-INTERNAL))
  (define-values (texts truncated-fields)
    (bounded-fields
     (list operation (failure-name error) (failure-message error)
           secondary-name "")))
  (call-as-atomic
   (lambda ()
     (when (= count capacity) (drop-oldest!))
     (vector-set!
      failures (modulo (+ head count) capacity)
      (failure-event next-sequence 0 layer 'process 0 0
                     primary-result
                     secondary-result secondary-count truncated-fields
                     (list-ref texts 0) (list-ref texts 1) (list-ref texts 2)
                     (list-ref texts 3) (list-ref texts 4)))
     (set! next-sequence (min (add1 next-sequence) u64-max))
     (set! count (add1 count)))))

;; Give up the oldest event and count it on the next one. The caller is in the
;; atomic section that needs the slot.
(define (drop-oldest!)
  (define dropped (vector-ref failures head))
  (vector-set! failures head #f)
  (set! head (modulo (add1 head) capacity))
  (set! count (sub1 count))
  (when (> count 0)
    (define first (vector-ref failures head))
    (vector-set!
     failures head
     (struct-copy failure-event first
                  [dropped-before
                   (min u64-max
                        (+ (failure-event-dropped-before first)
                           (failure-event-dropped-before dropped)
                           1))]))))

(define (run-ffi-finalizer! operation release #:layer [layer 'binding])
  (with-handlers ([raised-failure?
                   (lambda (error)
                     (record-runtime-failure! layer operation error)
                     (void))])
    (release)))

;; The resolver ran before this journal existed; its notes arrive now and any
;; later archive's notes follow directly.
(install-resolution-note-sink!
 (lambda (note)
   (record-runtime-failure! 'binding "library-resolution"
                            (exn:fail note (current-continuation-marks)))))

;; A cleanup failure that the failure raised before it could not carry.
(install-unretained-failure-sink!
 (lambda (error) (record-runtime-failure! 'binding "cleanup" error)))

(define (take-runtime-failures!)
  (call-as-atomic
   (lambda ()
     (define claimed
       (for/list ([offset (in-range count)])
         (define index (modulo (+ head offset) capacity))
         (begin0 (vector-ref failures index)
           (vector-set! failures index #f))))
     (set! head 0)
     (set! count 0)
     claimed)))
