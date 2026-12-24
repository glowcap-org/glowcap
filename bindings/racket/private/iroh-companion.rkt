#lang racket/base
;; Where the iroh transport lives, and the only way the binding reaches into it.
;;
;; The location and the load are one fact, kept here so they cannot drift.
;; `dial.rkt` and `../relay.rkt` both come through this module.
;;
;; The transport is loaded on demand rather than required, so a program that
;; never dials an iroh locator never opens the iroh library. Loading on demand
;; and running threads together needs care. `dynamic-require` does not hold a
;; lock across a module's body, and this module's body opens the sidecar's FFI
;; library, so it can block partway through, which leaves a window where a second
;; thread asking for the same module could see it half-built. `delay/sync` closes
;; that window: the first thread to ask runs the load, every other thread waits
;; for it, and they all continue against the finished module. Concurrent first
;; dials are then as safe as sequential ones.
(require racket/promise
         racket/runtime-path
         (only-in "turn.rkt" call-waiting))

(provide iroh-ref)

;; `private/iroh.rkt`, not `../glowcap-iroh.rkt`: the barrel re-exports only the
;; application surface and the provider/raw seams need it beside them. Loading
;; the implementation directly also keeps this a plain module load. Racket's
;; compile manager does not manage submodule requests, so a program running
;; against compiled bytecode answers one by expanding the enclosing module again,
;; and expanding this one loads the generated FFI table for syntax, which fails.
;;
;; A module is known by its resolved path, so the path used here has to be the
;; one a plain `require` would produce. `define-runtime-path` hands the path back
;; as spelled, and that is not always equal to the simplified path, so using it
;; as written risks naming a second module. A program that requires the barrel
;; and also dials an iroh locator would then be at risk of loading two copies,
;; each with its own FFI state. Simplifying here keeps one, no matter which way a
;; program arrives at it.
(define-runtime-path iroh-spelling "iroh.rkt")
(define iroh-path (simplify-path (cleanse-path iroh-spelling)))

;; Every name the binding reads out of the transport, fetched once, together,
;; under the promise.
;;
;; Forcing the module in and then asking for a name afterwards is not enough:
;; the second step re-enters the module system, and two threads dialing at once
;; enter it together. That is a real race rather than a theoretical one. Racket
;; expands the module on that first request, and two threads expanding it at the
;; same time leave one of them looking at a half-built module, which it reports
;; as an uninitialized variable in a Racket collection. Anything that gets one
;; dial to finish first hides it, so it shows up as a program that works the
;; first time and fails the second.
;;
;; Asking for the names inside the promise puts every entry into the module
;; system under the same lock. After that a lookup here touches a hash table and
;; nothing else.
(define iroh-bindings
  (delay/sync
   (hasheq 'IROH-REACH-DIRECT (dynamic-require iroh-path 'IROH-REACH-DIRECT)
           'make-iroh-config (dynamic-require iroh-path 'make-iroh-config)
           'dial-locator-for-relay (dynamic-require iroh-path 'dial-locator-for-relay)
           'dial-byte-transport (dynamic-require iroh-path 'dial-byte-transport)
           'iroh-loop-provider-parts (dynamic-require iroh-path 'iroh-loop-provider-parts)
           'iroh-adopt-loop! (dynamic-require iroh-path 'iroh-adopt-loop!))))

;; Read a binding out of the iroh transport, loading it exactly once. The load may wait
;; for another thread that is running it, or for a download of the iroh library.
(define (iroh-ref name)
  (hash-ref (call-waiting 'iroh (lambda () (force iroh-bindings))) name
            (lambda () (error 'iroh-ref "no such iroh binding: ~a" name))))
