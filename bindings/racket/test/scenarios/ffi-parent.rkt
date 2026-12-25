#lang racket/base
;; The FFI parent owns its children's lifetime: it releases them before its
;; own backend, finishes a teardown whose caller was killed, and reports every
;; teardown step that failed.

(require "prelude.rkt")

;; The caller that starts a teardown can be killed inside it. Park a child's
;; release, kill that caller, and prove the teardown still releases the child
;; and then the backend, and that a later caller returns.
(define child-release-started (make-semaphore 0))
(define allow-child-release (make-semaphore 0))
(define parent-released? (box #f))
(define child-released? (box #f))
(define test-parent
  (make-ffi-parent
   'parent
   (lambda (_)
     (expect (unbox child-released?) "FFI parent releases a child before its backend")
     (set-box! parent-released? #t))))
(void
 (ffi-parent-open-child
  test-parent 'child
  (lambda (_) 'child)
  (lambda (_)
    (semaphore-post child-release-started)
    (semaphore-wait allow-child-release)
    (set-box! child-released? #t))))
(define killed-closer
  (thread (lambda () (ffi-parent-release! test-parent))))
(semaphore-wait child-release-started)
(kill-thread killed-closer)
(expect (with-handlers ([(saying #rx"netlayer is closed") (lambda (_) #t)])
          (ffi-parent-open-child test-parent 'late-child (lambda (_) 'late) void)
          #f)
        "a closing FFI parent admits no child")
(define later-closer
  (thread (lambda () (ffi-parent-release! test-parent))))
(expect (not (sync/timeout 0.01 later-closer))
        "a later release waits for the teardown in flight")
(semaphore-post allow-child-release)
(expect (sync/timeout 10 later-closer)
        "a teardown whose caller was killed still finishes")
(expect (unbox parent-released?) "FFI parent releases its backend after a killed caller")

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
(void (ffi-parent-open-child failed-parent 'accept (lambda (_) 'accepted) (lambda (_) (raise #f))))
(expect (with-handlers ([(lambda (raised) (eq? raised #f)) (lambda (_) #t)])
          (ffi-parent-release! failed-parent)
          #f)
        "a child's release can report any Racket failure value")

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
