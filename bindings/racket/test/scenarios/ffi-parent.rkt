#lang racket/base
;; The FFI parent owns its children's lifetime: it releases them before its
;; own backend, waits for an operation still in flight, and reports every
;; teardown step that failed.

(require "prelude.rkt")

;; A child completed after close sealed admission still borrows the parent's
;; FFI backend until its own release returns. Keep that cleanup parked and
;; prove parent destruction cannot pass the outstanding operation lease.
(define child-created (make-semaphore 0))
(define allow-child-return (make-semaphore 0))
(define child-release-started (make-semaphore 0))
(define allow-child-release (make-semaphore 0))
(define parent-closing (make-semaphore 0))
(define parent-released? (box #f))
(define child-released? (box #f))
(define test-parent
  (make-ffi-parent
   'parent
   (lambda (_)
     (expect (unbox child-released?)
             "FFI parent waits through rejected-child cleanup")
     (set-box! parent-released? #t))
   (lambda (_) (semaphore-post parent-closing))))
(define opener
  (thread
   (lambda ()
     (with-handlers ([exn:fail? void])
       (ffi-parent-open-child
        test-parent
        'late-child
        (lambda (_)
          (semaphore-post child-created)
          (semaphore-wait allow-child-return)
          'child)
        (lambda (_)
          (semaphore-post child-release-started)
          (semaphore-wait allow-child-release)
          (set-box! child-released? #t)))))))
(semaphore-wait child-created)
(define parent-closer
  (thread (lambda () (ffi-parent-release! test-parent))))
(semaphore-wait parent-closing)
(semaphore-post allow-child-return)
(semaphore-wait child-release-started)
(sleep 0.01)
(expect (not (unbox parent-released?))
        "FFI parent keeps the lease until late-child release finishes")
(semaphore-post allow-child-release)
(thread-wait opener)
(thread-wait parent-closer)
(expect (unbox parent-released?) "FFI parent releases after late-child cleanup")

;; The parent is the FFI lifetime authority, so its registry must keep an
;; otherwise unreachable child alive until ordered teardown releases the child
;; before the parent backend. A weak registry makes finalizer order decide
;; whether the child still borrows freed FFI state.
(define retained-child-release-count (box 0))
(define retaining-parent (make-ffi-parent 'parent void))
(define retained-child-weak #f)
(let ([child (box 'child)])
  (set! retained-child-weak (make-weak-box child))
  (ffi-parent-open-child retaining-parent 'retained-child
                         (lambda (_) child)
                         (lambda (_)
                           (set-box! retained-child-release-count
                                     (add1 (unbox retained-child-release-count)))))
  (void))
(collect-garbage)
(collect-garbage)
(expect (weak-box-value retained-child-weak)
        "FFI parent strongly retains children through teardown")
(ffi-parent-release! retaining-parent)
(expect (= 1 (unbox retained-child-release-count))
        "FFI parent releases each retained child exactly once")

(define failed-parent (make-ffi-parent 'parent void))
(void (ffi-parent-adopt-or-release! failed-parent 'accepted (lambda (_) (raise #f)) 'accept))
(expect (with-handlers ([(lambda (raised) (eq? raised #f)) (lambda (_) #t)])
          (ffi-parent-release! failed-parent)
          #f)
        "an accepted child can report any Racket failure value")

;; Every teardown step runs, and the failure raised afterward counts the later ones.
(define twice-failed-parent
  (make-ffi-parent 'parent
                   (lambda (_) (raise (make-glowcap-error ERR-INTERNAL "parent release failed")))
                   (lambda (_) (raise (make-glowcap-error ERR-IO "parent shutdown failed")))))
(define twice-failed
  (with-handlers ([exn:fail:glowcap? values])
    (ffi-parent-release! twice-failed-parent)
    #f))
(expect (and twice-failed
             (= (exn:fail:glowcap-code twice-failed) ERR-IO)
             (= (exn:fail:glowcap-secondary-count twice-failed) 1)
             (= (exn:fail:glowcap-secondary-code twice-failed) ERR-INTERNAL))
        "FFI parent teardown raises its first failure carrying the later one")
