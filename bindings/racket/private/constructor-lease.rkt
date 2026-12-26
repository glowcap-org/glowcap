#lang racket/base
;; The reference a transport constructor returns, held while its handle is
;; registered with a driver and then released exactly once. Registration takes
;; its own reference, so a second release would free a handle the driver still
;; uses.

(require ffi/unsafe/atomic
         "errors.rkt"
         "ffi-parent.rkt")

(provide call-with-constructor-lease)

(struct lease (handle release released?))

;; Run once, on whichever of the ordinary path, the failure path, or the
;; collector reaches it first.
(define (release-lease! held)
  (call-as-atomic
   (lambda ()
     (unless (unbox (lease-released? held))
       (set-box! (lease-released? held) #t)
       ((lease-release held) (lease-handle held))))))

;; Call `(use handle)` with the handle `(construct)` returns, then
;; `(release handle)`. The handle gets its owner in the atomic section that
;; makes it, so a caller killed inside `use` leaves it to the collector under
;; `finalizer-name`. Breaks wait until the reference is released. When `use`
;; raises, that failure is raised with a failed release attached.
(define (call-with-constructor-lease finalizer-name construct release use)
  (parameterize-break #f
    (define held
      (call-as-atomic
       (lambda ()
         (define made (lease (construct) release (box #f)))
         (register-transport-finalizer! made finalizer-name release-lease!)
         made)))
    (define result
      (with-handlers ([raised-failure?
                       (lambda (primary)
                         (raise-after-cleanups primary (list (lambda () (release-lease! held)))))])
        (use (lease-handle held))))
    (release-lease! held)
    result))

(module+ test
  (require rackunit)
  (define (counted)
    (define releases (box 0))
    (values releases (lambda (_handle) (set-box! releases (add1 (unbox releases))))))

  ;; The ordinary path releases once and returns what `use` returned.
  (let-values ([(releases release) (counted)])
    (check-equal? (call-with-constructor-lease "test.finalize" (lambda () 'h) release
                                               (lambda (handle) (list handle 'used)))
                  '(h used))
    (check-equal? (unbox releases) 1))

  ;; A failed use releases once and raises the use's own failure.
  (let-values ([(releases release) (counted)])
    (check-exn #rx"use failed"
               (lambda ()
                 (call-with-constructor-lease "test.finalize" (lambda () 'h) release
                                              (lambda (_handle) (error "use failed")))))
    (check-equal? (unbox releases) 1))

  ;; A release that reports a failure has still spent the reference.
  (let ([releases (box 0)])
    (check-exn #rx"release failed"
               (lambda ()
                 (call-with-constructor-lease
                  "test.finalize" (lambda () 'h)
                  (lambda (_handle)
                    (set-box! releases (add1 (unbox releases)))
                    (error "release failed"))
                  void)))
    (check-equal? (unbox releases) 1)))
