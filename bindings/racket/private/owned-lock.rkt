#lang racket/base
;; Internal: a reentrant lock that a dead thread cannot hold.
;;
;; A semaphore remembers that it was taken, not who took it, so a thread killed
;; inside `call-with-semaphore` leaves every later caller waiting for good. This
;; lock's only state is its owner thread and the queue behind it. A dead owner
;; has released the lock, and whoever waits passes the lock on.
;;
;; Every change of state is one short atomic section, so a kill lands before it
;; or after it. The lock passes in arrival order. Each waiter watches the owner
;; and every thread queued ahead of it, because the lock can only reach it
;; through one of those.
;;
;; A thread in atomic mode cannot wait, because no other thread runs until it
;; leaves that mode. Such a caller takes the lock at once or is refused.

(require ffi/unsafe/atomic
         (only-in "turn.rkt" park))

(provide make-owned-lock
         owned-lock-held?
         owned-lock-waiter?
         call-with-owned-lock)

;; `owner` is #f only while nothing live is queued. `queue` holds waiters in
;; arrival order.
(struct owned-lock ([owner #:mutable] [queue #:mutable]))
(struct waiter (thread granted))

(define (make-owned-lock) (owned-lock #f '()))

(define (owned-lock-held? l) (eq? (owned-lock-owner l) (current-thread)))

;; Whether `t` is alive and queued for the lock.
(define (owned-lock-waiter? l t)
  (and (not (thread-dead? t))
       (ormap (lambda (w) (eq? (waiter-thread w) t)) (owned-lock-queue l))))

;; Run `thunk` as the owner. The wait honors the caller's break setting, and it
;; either takes the lock or raises the break. A call from the owner runs at once.
;; The barrier keeps a continuation captured inside from entering again unowned.
;; `refuse` raises for a caller in atomic mode that would have to wait. It runs
;; before anything has changed.
(define (call-with-owned-lock l thunk #:refuse [refuse refuse-atomic-wait])
  (cond
    [(owned-lock-held? l) (thunk)]
    [else
     (define breakable? (break-enabled))
     (call-with-continuation-barrier
      (lambda ()
        (begin0
          (parameterize-break #f
            (acquire! l breakable? refuse)
            (dynamic-wind
             void
             (lambda () (parameterize-break breakable? (thunk)))
             (lambda () (release! l))))
          ;; A break the thunk deferred ends this call, not a later one.
          ;; Enabling breaks delivers it, and leaving a scope that disabled
          ;; them does not.
          (when breakable? (parameterize-break #t (void))))))]))

(define (refuse-atomic-wait)
  (error 'call-with-owned-lock "a caller in atomic mode cannot wait for this lock"))

(define (acquire! l breakable? refuse)
  (define may-wait? (not (in-atomic-mode?)))
  (start-atomic)
  ;; A lock whose owner died is free unless a live thread is queued for it.
  (unless may-wait? (pass-on! l))
  (cond
    [(and (not may-wait?) (owned-lock-owner l))
     (end-atomic)
     (refuse)]
    [(or (owned-lock-owner l) (pair? (owned-lock-queue l)))
     (define w (waiter (current-thread) (make-semaphore 0)))
     (set-owned-lock-queue! l (append (owned-lock-queue l) (list w)))
     (pass-on! l)
     (end-atomic)
     (with-handlers ([void (lambda (raised) (withdraw! l w) (raise raised))])
       (await-grant l w breakable?))]
    [else
     (set-owned-lock-owner! l (current-thread))
     (end-atomic)]))

(define (await-grant l w breakable?)
  (define granted (waiter-granted w))
  (let loop ()
    (unless (eq? granted (apply park 'host-lock #:breakable? breakable? granted
                                 (map thread-dead-evt (threads-ahead l w))))
      (start-atomic)
      (pass-on! l)
      (end-atomic)
      (loop))))

;; The owner and every thread queued before `w`, or none once `w` owns the lock.
(define (threads-ahead l w)
  (start-atomic)
  (define ahead
    (if (memq w (owned-lock-queue l))
        (cons (owned-lock-owner l)
              (let loop ([queue (owned-lock-queue l)])
                (if (eq? (car queue) w)
                    '()
                    (cons (waiter-thread (car queue)) (loop (cdr queue))))))
        '()))
  (end-atomic)
  ahead)

;; A break ended the wait. The lock may already have been passed to this waiter,
;; and then it goes on to the next one.
(define (withdraw! l w)
  (start-atomic)
  (if (memq w (owned-lock-queue l))
      (set-owned-lock-queue! l (remq w (owned-lock-queue l)))
      (set-owned-lock-owner! l #f))
  (pass-on! l)
  (end-atomic))

(define (release! l)
  (start-atomic)
  (set-owned-lock-owner! l #f)
  (pass-on! l)
  (end-atomic))

;; Drop the dead waiters, and give a lock without a live owner to the first live
;; one. The caller is in atomic mode.
(define (pass-on! l)
  (define owner (owned-lock-owner l))
  (define live
    (for/list ([w (in-list (owned-lock-queue l))]
               #:unless (thread-dead? (waiter-thread w)))
      w))
  (cond
    [(and owner (not (thread-dead? owner))) (set-owned-lock-queue! l live)]
    [(null? live)
     (set-owned-lock-owner! l #f)
     (set-owned-lock-queue! l '())]
    [else
     (set-owned-lock-owner! l (waiter-thread (car live)))
     (set-owned-lock-queue! l (cdr live))
     (semaphore-post (waiter-granted (car live)))]))

(module+ test
  (require rackunit)

  ;; A thread that holds `l` until it is killed or `let-go` is posted.
  (define (hold l let-go)
    (define held (make-semaphore 0))
    (define holder
      (thread
       (lambda ()
         (call-with-owned-lock
          l (lambda () (semaphore-post held) (semaphore-wait let-go))))))
    (check-not-false (sync/timeout 5 held))
    holder)

  ;; Threads that note their names in the order they own `l`, each queued before
  ;; the next one starts.
  (define (queue-behind l names note!)
    (for/list ([name (in-list names)])
      (define queued (add1 (length (owned-lock-queue l))))
      (define t (thread (lambda () (call-with-owned-lock l (lambda () (note! name))))))
      (let wait () (unless (= queued (length (owned-lock-queue l))) (sleep 0) (wait)))
      t))

  (define (recorder)
    (define seen '())
    (values (lambda (name) (set! seen (append seen (list name))))
            (lambda () seen)))

  (define (ended? t) (and (sync/timeout 5 t) #t))

  (test-case "the owner enters again, and every exit releases"
    (define l (make-owned-lock))
    (check-equal? (call-with-owned-lock l (lambda () (call-with-owned-lock l (lambda () 'inner))))
                  'inner)
    (check-exn exn:fail? (lambda () (call-with-owned-lock l (lambda () (error "escaped")))))
    (check-false (owned-lock-held? l))
    (check-true (ended? (thread (lambda () (call-with-owned-lock l void))))))

  (test-case "a break deferred inside ends the call that deferred it"
    (define l (make-owned-lock))
    (define ended (box #f))
    (check-true
     (ended?
      (thread
       (lambda ()
         (set-box! ended
                   (with-handlers ([exn:break? (lambda (_) 'broken)])
                     (call-with-owned-lock
                      l (lambda () (parameterize-break #f (break-thread (current-thread)))))
                     'returned))))))
    (check-eq? (unbox ended) 'broken)
    (check-false (owned-lock-owner l)))

  (test-case "the lock passes in arrival order"
    (define l (make-owned-lock))
    (define let-go (make-semaphore 0))
    (define-values (note! seen) (recorder))
    (define holder (hold l let-go))
    (define waiting (queue-behind l '(a b c) note!))
    (check-true (andmap (lambda (t) (owned-lock-waiter? l t)) waiting))
    (check-false (owned-lock-waiter? l holder))
    (semaphore-post let-go)
    (check-true (andmap ended? waiting))
    (check-equal? (seen) '(a b c)))

  (test-case "a killed owner releases the lock to the threads already waiting"
    (define l (make-owned-lock))
    (define-values (note! seen) (recorder))
    (define holder (hold l (make-semaphore 0)))
    (define waiting (queue-behind l '(a b) note!))
    (kill-thread holder)
    (check-true (andmap ended? waiting))
    (check-equal? (seen) '(a b)))

  (test-case "a killed owner releases the lock to a later caller"
    (define l (make-owned-lock))
    (kill-thread (hold l (make-semaphore 0)))
    (check-true (ended? (thread (lambda () (call-with-owned-lock l void))))))

  (test-case "a caller in atomic mode takes a free lock and is refused a held one"
    (define l (make-owned-lock))
    (define (try)
      (with-handlers ([symbol? values])
        (call-as-atomic
         (lambda ()
           (call-with-owned-lock l (lambda () 'ran) #:refuse (lambda () (raise 'refused)))))))
    (check-eq? (try) 'ran)
    (define holder (hold l (make-semaphore 0)))
    (check-eq? (try) 'refused)
    (check-equal? (owned-lock-queue l) '())
    (kill-thread holder)
    (check-eq? (try) 'ran)
    ;; The queued thread owns the lock once the holder dies.
    (define second (hold l (make-semaphore 0)))
    (define-values (note! seen) (recorder))
    (define waiting (queue-behind l '(a) note!))
    (kill-thread second)
    (check-eq? (try) 'refused)
    (check-true (andmap ended? waiting))
    (check-equal? (seen) '(a))
    (check-false (owned-lock-waiter? l (car waiting))))

  (test-case "a killed or broken waiter costs the threads behind it nothing"
    (for ([end! (in-list (list kill-thread break-thread))])
      (define l (make-owned-lock))
      (define let-go (make-semaphore 0))
      (define-values (note! seen) (recorder))
      (hold l let-go)
      (define waiting
        (parameterize ([uncaught-exception-handler (lambda (_) ((error-escape-handler)))])
          (queue-behind l '(a b) note!)))
      (end! (car waiting))
      (check-true (ended? (car waiting)))
      (semaphore-post let-go)
      (check-true (ended? (cadr waiting)))
      (check-equal? (seen) '(b)))))
