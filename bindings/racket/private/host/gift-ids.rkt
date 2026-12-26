#lang racket/base
;; Internal: the entropy the binding supplies for third-party gifts. The library
;; asks with a NEED_GIFT_ID action and originates the claimed handoff itself.
;;
;; Entropy comes from a port, which nothing in atomic mode may read. The ticket
;; therefore waits on the Host while a drain leaves its atomic section, draws, and
;; enters the next one. It is dropped in one atomic section with the library call
;; that answers it, whatever that call returns.

(require racket/random
         "../ffi-shared.rkt"
         "../ffi-host.rkt"
         "../constants.rkt"
         "../errors.rkt"
         "state.rkt")

(provide host-park-gift-ticket!
         host-gift-ids-needed?
         draw-gift-ids
         host-answer-gift-tickets!)

;; The caller is in the atomic section that takes the action.
(define (host-park-gift-ticket! m ticket)
  (define tickets (host-gift-tickets m))
  (set-box! tickets (append (unbox tickets) (list ticket))))

(define (host-gift-ids-needed? m) (pair? (unbox (host-gift-tickets m))))

;; Draw one id for every ticket waiting now, or the failure where a draw failed. The caller
;; is outside the Host lock, so another drain may answer the same tickets first. The
;; ids name nothing until then, and a spare one is dropped.
(define (draw-gift-ids m)
  (draw-ids (host-gift-tickets m) (lambda () (crypto-random-bytes 32))))

(define (draw-ids tickets draw)
  (for/list ([_ (in-list (unbox tickets))])
    (with-handlers ([exn:fail? entropy-failure]) (draw))))

(define (entropy-failure error)
  (make-glowcap-error ERR-INTERNAL
                      (format "no entropy for a gift id: ~a" (exn-message error))))

;; Answer the waiting tickets, oldest first, until the ids run out. The library
;; hears of a failed draw and refuses the gift. It flushes a handoff's legs,
;; exporter first. The caller is in the locked half of a drain.
(define (host-answer-gift-tickets! m ids)
  (define ptr (host-ptr m))
  (answer-tickets!
   (host-gift-tickets m)
   ids
   (lambda (ticket id) (glowcap_host_provide_gift_id ptr ticket (pin-immobile id) 32))
   (lambda (ticket) (glowcap_host_gift_id_failed ptr ticket))
   host-failure
   (lambda (failure) (host-record-binding-failure! m "host.action" failure))))

;; A failed draw is recorded here, because the library is told only that the gift failed.
;; No refused answer clears with time, so none is repeated, and a ticket's first refusal is
;; recorded. ERR-INTERNAL is the cause of a handoff the library has already settled. It
;; refuses any other answer without settling the ticket, and hears that the gift failed
;; instead.
(define (answer-tickets! tickets ids provide failed refusal record!)
  (for ([id (in-list ids)]
        #:when (pair? (unbox tickets)))
    (define ticket (car (unbox tickets)))
    (set-box! tickets (cdr (unbox tickets)))
    (define drawn? (bytes? id))
    (unless drawn? (record! id))
    (define provided (if drawn? (provide ticket id) (failed ticket)))
    (unless (= provided OK) (record! (refusal provided)))
    (when (and drawn? (not (memv provided (list OK ERR-INTERNAL))))
      (void (failed ticket)))))

(module+ test
  (require rackunit)
  (define calls '())
  (define (note! call) (set! calls (append calls (list call))))
  (define (note-provide ticket id) (note! (list 'provide ticket (bytes-length id))) OK)
  (define (note-failed ticket) (note! (list 'failed ticket)) OK)
  (define (note-record failure)
    (note! (list 'record (if (exn? failure) (exn-message failure) failure))))
  (define (draw) (make-bytes 32))

  (define tickets (box '(1 2)))
  (define ids (draw-ids tickets draw))
  (check-equal? (length ids) 2)
  ;; A ticket that arrives after the draw waits for the next one, and an id with
  ;; no ticket left is dropped.
  (set-box! tickets '(1 2 3))
  (answer-tickets! tickets ids note-provide note-failed values note-record)
  (check-equal? calls '((provide 1 32) (provide 2 32)))
  (check-equal? (unbox tickets) '(3))
  (answer-tickets! tickets (list (draw) (draw)) note-provide note-failed values note-record)
  (check-equal? calls '((provide 1 32) (provide 2 32) (provide 3 32)))

  ;; A thread killed while it draws has answered nothing, so the ticket waits.
  (define drawing (make-semaphore 0))
  (define killed
    (thread (lambda ()
              (draw-ids tickets (lambda () (semaphore-post drawing) (sync never-evt))))))
  (set-box! tickets '(3))
  (check-not-false (sync/timeout 5 drawing))
  (kill-thread killed)
  (check-equal? (unbox tickets) '(3))

  (set! calls '())
  (answer-tickets! tickets (draw-ids tickets (lambda () (error 'entropy "unavailable")))
                   note-provide note-failed values note-record)
  (check-equal? calls '((record "no entropy for a gift id: entropy: unavailable") (failed 3)))

  ;; A refused answer is recorded once and never repeated, and the ticket behind it is
  ;; answered. Only a refusal that settled nothing is followed by a failed gift.
  (for ([code (in-list (list ERR-INTERNAL ERR-INVALID-ARGUMENT))]
        [then (in-list '(() ((failed 4))))])
    (set! calls '())
    (set-box! tickets '(4 5))
    (answer-tickets! tickets (draw-ids tickets draw)
                     (lambda (ticket id)
                       (note-provide ticket id)
                       (if (= ticket 4) code OK))
                     note-failed values note-record)
    (check-equal? calls `((provide 4 32) (record ,code) ,@then (provide 5 32)))
    (check-equal? (unbox tickets) '())))
