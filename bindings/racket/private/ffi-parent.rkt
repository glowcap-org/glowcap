#lang racket/base
;; One linear lifetime for an FFI parent handle whose children borrow it.
;; Close seals admission, requests FFI cancellation, retires children, and only
;; then releases the parent.
;;
;; Every change to a parent's state is one atomic section, and a foreign call
;; that makes a child shares the section that records it. A thread killed at
;; any point therefore leaves the parent consistent: a child is either unmade or
;; in the registry that close releases.

(require ffi/unsafe
         ffi/unsafe/atomic
         ffi/unsafe/port
         "errors.rkt"
         "finalizer-diagnostics.rkt"
         "kept-thread.rkt"
         "turn.rkt")

(provide make-ffi-parent
         ffi-parent-open-child
         ffi-parent-accept-child
         ffi-parent-forget!
         ffi-parent-release!
         register-transport-finalizer!)

;; `children` maps each child to its release and is #f once close has taken it.
;; `closed` is posted when teardown ends, and `failure` then boxes what it raised.
(struct ffi-parent
  (handle children closing? closed failure shutdown release)
  #:mutable)

(define (make-ffi-parent handle release [shutdown (lambda (_) (void))])
  (ffi-parent handle (make-hasheq) #f (make-semaphore 0) #f shutdown release))

;; Record a made child. Call in the atomic section that found the parent open
;; and made the child.
(define (adopt-child! parent child release-child)
  (hash-set! (ffi-parent-children parent) child release-child))

;; Make one child from the parent's handle and return it adopted. `make-child`
;; only calls foreign code and releases what it made if it raises. The foreign
;; call stops every thread of the place while it runs, so sharing its atomic
;; section with the adoption costs nothing and leaves no point where a kill or a
;; close finds a child the parent does not hold.
(define (ffi-parent-open-child parent who make-child release-child)
  (call-as-atomic
   (lambda ()
     (when (ffi-parent-closing? parent)
       (error who "netlayer is closed"))
     (define child (make-child (ffi-parent-handle parent)))
     (adopt-child! parent child release-child)
     child)))

;; Accept one connection from a listener child and return it adopted by
;; `parent`, with its finalizer registered. `accepts` and `closing` are the
;; listener's: a box counting the connections it has accepted, and the semaphore
;; its release posts. `readiness-fd` returns the listener's descriptor or raises
;; once the listener is closed. `accept` makes the foreign call and wraps its
;; connection, or returns #f when none was queued.
;;
;; The foreign accept runs on the place's own thread, so it must never wait: a
;; readable descriptor is a hint, and a connection can vanish before it is taken.
;; A transport whose arrivals can vanish passes an accept that only takes a queued
;; one. An accepter parks holding nothing, and one atomic section holds the checks,
;; the call, the adoption and the finalizer, so a kill leaves the listener as it
;; was or the connection owned, a close finds every connection in the parent's
;; list, and a release waits for no thread.
;;
;; One readable descriptor wakes every parked accepter, and one connection is all
;; it promises. The first to accept moves the count, and the rest see it moved and
;; watch the descriptor again.
(define (ffi-parent-accept-child parent who
                                 #:accepts accepts
                                 #:closing closing
                                 #:readiness-fd readiness-fd
                                 #:accept accept
                                 #:release release-child
                                 #:finalizer finalizer-name)
  (refuse-wait-in-turn who)
  (let loop ()
    (define seen (unbox accepts))
    (define ready
      (call-as-atomic
       (lambda ()
         (define fd (readiness-fd))
         (or (unsafe-file-descriptor->semaphore fd 'read)
             (error who "listener fd ~a is not pollable" fd)))))
    (define outcome
      (park who
            (handle-evt (semaphore-peek-evt ready) (lambda (_) 'ready))
            (handle-evt (semaphore-peek-evt closing) (lambda (_) 'closing))))
    (when (eq? outcome 'closing)
      (error who "listener is closed"))
    (define accepted
      (call-as-atomic
       (lambda ()
         ;; A closing parent takes no connection: its teardown releases the
         ;; children it holds and then the netlayer under them, and a
         ;; connection accepted after that list was taken would outlive both.
         (when (ffi-parent-closing? parent)
           (error who "netlayer is closed"))
         (readiness-fd)
         (and (= seen (unbox accepts))
              (let ([child (begin (set-box! accepts (add1 seen))
                                  (accept))])
                (and child
                     (begin
                       (register-transport-finalizer! child finalizer-name release-child)
                       (adopt-child! parent child release-child)
                       child)))))))
    (or accepted (loop))))

;; Release `child` when the collector finds it unreachable. A finalizer has no
;; caller, so a failed release goes to the runtime failure journal under `name`.
(define (register-transport-finalizer! child name release-child)
  (register-finalizer
   child
   (lambda (unreachable)
     (run-ffi-finalizer! name (lambda () (release-child unreachable)) #:layer 'transport))))

(define (ffi-parent-forget! parent child)
  (call-as-atomic
   (lambda ()
     (when (ffi-parent-children parent)
       (hash-remove! (ffi-parent-children parent) child)))))

;; `release-child` and the FFI shutdown/release callbacks are idempotent. The
;; first caller claims the teardown and starts it on a thread the binding keeps,
;; in one atomic section, so killing that caller stops no phase and strands no
;; later one. Every caller then waits for it. The claiming caller is the one
;; teardown answers to: its breaks are off from before the claim, so it waits
;; whatever they are and raises the first failure. When it is gone by then, the
;; failure goes to the journal under "netlayer.release".
(define (ffi-parent-release! parent)
  (refuse-wait-in-turn 'netlayer-release!)
  (define breakable? (break-enabled))
  (parameterize-break #f
    (define claimed?
      (call-as-atomic
       (lambda ()
         (and (not (ffi-parent-closing? parent))
              (let ([children (ffi-parent-children parent)]
                    [handle (ffi-parent-handle parent)]
                    [claimant (current-thread)])
                (set-ffi-parent-closing?! parent #t)
                (set-ffi-parent-children! parent #f)
                (set-ffi-parent-handle! parent #f)
                (kept-thread (lambda () (run-teardown! parent handle children claimant)))
                #t)))))
    (cond
      [claimed?
       (park 'netlayer-release! (semaphore-peek-evt (ffi-parent-closed parent)))
       (define failure (ffi-parent-failure parent))
       (when failure (raise (unbox failure)))]
      [else
       (parameterize-break breakable?
         (park 'netlayer-release! (semaphore-peek-evt (ffi-parent-closed parent))))])))

;; Cancellation comes first, so a child's release finds its foreign calls ended.
;; Teardown remembers the first failure while still completing every phase, so a
;; bad release cannot strand the parent or a waiting caller.
(define (run-teardown! parent handle children claimant)
  (define failure #f)
  (define (attempt thunk)
    (with-handlers ([(lambda (_) #t)
                     (lambda (raised)
                       (set! failure
                             (box (if failure (retain-cleanup-failure (unbox failure) raised) raised))))])
      (thunk)))
  (attempt (lambda () ((ffi-parent-shutdown parent) handle)))
  (for ([(child release-child) (in-hash children)])
    (attempt (lambda () (release-child child))))
  (attempt (lambda () ((ffi-parent-release parent) handle)))
  (cond
    [(and failure (thread-dead? claimant))
     (run-ffi-finalizer! "netlayer.release" (lambda () (raise (unbox failure))) #:layer 'transport)]
    [else (set-ffi-parent-failure! parent failure)])
  (semaphore-post (ffi-parent-closed parent)))
