#lang racket/base
;; Internal: the entropy the binding supplies for third-party gifts. The library
;; asks with a NEED_GIFT_ID action and originates the claimed handoff itself.
;;
;; Entropy comes from a port, which the atomic section that takes an action must
;; not read. The ticket therefore waits on the Host until a drain draws for it.
;; It is dropped in one atomic section with the library call that answers it. A
;; call the library refuses leaves the ticket pending there, so it stays here too.
;; Every procedure here runs under the Host lock.

(require ffi/unsafe/atomic
         racket/random
         "../ffi-shared.rkt"
         "../ffi-host.rkt"
         "../errors.rkt"
         "state.rkt")

(provide host-park-gift-ticket!
         host-answer-gift-tickets!)

;; The caller is in the atomic section that takes the action.
(define (host-park-gift-ticket! m ticket)
  (define tickets (host-gift-tickets m))
  (set-box! tickets (append (unbox tickets) (list ticket))))

;; Answer every waiting ticket, oldest first, and say whether there were any.
;; Entropy is drawn only here, when a reply becomes a gift. The library flushes
;; the handoff's legs, exporter first.
(define (host-answer-gift-tickets! m)
  (define ptr (host-ptr m))
  (answer-tickets!
   (host-gift-tickets m)
   (lambda () (crypto-random-bytes 32))
   (lambda (ticket id)
     (check/host (glowcap_host_provide_gift_id ptr ticket (pin-immobile id) 32)))
   (lambda (ticket)
     (check/host (glowcap_host_gift_id_failed ptr ticket)))))

(define (answer-tickets! tickets draw provide failed)
  (let loop ([any? #f])
    (cond
      [(null? (unbox tickets)) any?]
      [else
       (define ticket (car (unbox tickets)))
       ;; The library hears of a failed draw and refuses the gift.
       (define id (with-handlers ([exn:fail? (lambda (_error) #f)]) (draw)))
       (call-as-atomic
        (lambda ()
          (if id (provide ticket id) (failed ticket))
          (set-box! tickets (cdr (unbox tickets)))))
       (loop #t)])))

(module+ test
  (require rackunit)
  (define calls '())
  (define (note! call) (set! calls (append calls (list call))))
  (define (note-provide ticket id) (note! (list 'provide ticket (bytes-length id))))
  (define (note-failed ticket) (note! (list 'failed ticket)))
  (define (draw) (make-bytes 32))

  (define tickets (box '(1 2)))
  (check-true (answer-tickets! tickets draw note-provide note-failed))
  (check-equal? calls '((provide 1 32) (provide 2 32)))
  (check-false (answer-tickets! tickets draw note-provide note-failed))

  (set! calls '())
  (set-box! tickets '(3))
  (check-true (answer-tickets! tickets (lambda () (error 'entropy "unavailable")) note-provide note-failed))
  (check-equal? calls '((failed 3)))

  ;; A refused ticket raises the refusal and waits for the next drain.
  (set-box! tickets '(4 5))
  (define refusal (exn:fail "ticket refused" (current-continuation-marks)))
  (check-exn (lambda (error) (eq? error refusal))
             (lambda ()
               (answer-tickets! tickets draw (lambda (_ticket _id) (raise refusal)) note-failed)))
  (check-equal? (unbox tickets) '(4 5))

  ;; A thread killed while it draws leaves the ticket for the next drain.
  (set! calls '())
  (define drawing (make-semaphore 0))
  (define drain
    (thread
     (lambda ()
       (answer-tickets! tickets
                        (lambda () (semaphore-post drawing) (sync never-evt))
                        note-provide note-failed))))
  (check-not-false (sync/timeout 5 drawing))
  (kill-thread drain)
  (check-true (answer-tickets! tickets draw note-provide note-failed))
  (check-equal? calls '((provide 4 32) (provide 5 32))))
