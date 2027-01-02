#lang racket/base
;; Internal: one writer pass for a byte-fed session. The session's writer
;; thread (`outbound.rkt`) is the only caller: it takes and writes the frames the core
;; queued one at a time, so no reader ever waits on a write.

(require ffi/unsafe/atomic
         "../late.rkt"
         "../constants.rkt"
         "../ffi-ocapn.rkt"
         "../ffi-host.rkt"
         "../ffi-shared.rkt"
         "../errors.rkt"
         "../async.rkt"
         (only-in "../turn.rkt" park)
         "../host/state.rkt"
         "outbound.rkt"
         "state.rkt"
         (only-in "verdict.rkt" read-last-abort))

;; `late-require` breaks the pump ↔ write cycle: session builds each writer
;; with this pass, and the writer ends its session through pump.
(late-require
 ["../action.rkt"
  (retry-take-later!)]
 ["../pump.rkt"
  (end-failed-take! end-failed-write!)])

(provide write-session-outbound!)

;; The library's take of one frame. A test replaces it with one that fails.
(define host-take-outbound (box glowcap_host_session_take_outbound))

;; A take that ended the session, or whose refusal ends it. `error` is what only this binding
;; can report, a call the library could not accept or a cause that could not be read. It is
;; #f when the report of the transport names the failure.
(struct failed-take (error))

;; One writer pass for `c`, run only on its writer thread. A popped frame
;; cannot be replayed, and the stream may contain only its prefix, so a failed
;; write ends this session, settling its far vows closed, and keeps the exact
;; write error observable on it, as the consequence of any failure the session already
;; has. Returns #f after such a failure, and after a take that ended the session.
(define (write-session-outbound! c)
  (with-handlers ([raised-failure?
                   (lambda (error)
                     (end-failed-write! c error)
                     #f)])
    (write-pending! c)))

;; Take the next frame the core queued on `c` as a list of its byte vectors, or
;; return #f when the queue is empty. An event means that the library had no memory to seal
;; the frame and still holds it, which is the one failed take that ends nothing, and it is
;; ready on a new FLUSH or the Host's retry tick. The host
;; returns canonical outer framing for clear sessions and an empty prefix for wire-ready
;; sealed payloads. Only the session's writer calls this, holding the host lock
;; (`take_outbound` is a host verb), and it writes the frame after the lock releases.
(define (take-frame! c [rechecked? #f])
  (define mf (session-outbound-frame c))
  (define prefix (session-outbound-prefix c))
  (define-values (rc prefix-len)
    ((unbox host-take-outbound) (session-ptr c) mf prefix (bytes-length prefix)))
  (cond
    [(= rc WOULD-BLOCK) #f]
    [(not (= rc OK))
     (define error (host-failure rc))
     (with-handlers ([raised-failure? failed-take])
       (cond
         [(read-last-abort c) (failed-take #f)]
         [else
          (case (pump-refusal rc #t)
            [(memory) (call-as-atomic
                       (lambda () (outbound-retry-evt (session-outbound c) (retry-take-later! (session-host c)))))]
            [(recheck) (if rechecked? (failed-take error) (take-frame! c #t))]
            [(misuse) (failed-take error)]
            [else (failed-take #f)])]))]
    [else
     (set-box! (session-frame-in-hand? c) #t)
     (define payload
       (dynamic-wind
        void
        (lambda ()
          (bytes<-c (GlowcapManagedFrame-bytes mf) (GlowcapManagedFrame-len mf)))
        (lambda () (glowcap_managed_frame_release mf))))
     (if (zero? prefix-len) (list payload) (list (subbytes prefix 0 prefix-len) payload))]))

;; Write every frame the core queued on `c`, one at a time: take a frame under the
;; host lock, release the lock, write and flush the frame, and repeat until the queue
;; is empty. A frame stays in hand until its flush returns, so a report of a lost
;; transport names at most one. Only the session's writer runs this, so writes never
;; interleave and no reader waits on them. A frame that waits for memory keeps this pass
;; open, so nobody takes it for written, until its transport closes. The close deadline
;; still bounds a close. Returns whether the session goes on.
(define (write-pending! c)
  ;; A loop-owned host's wire belongs to the loop (ADR-0024): its steps flush queued
  ;; outbound themselves, and `take_outbound` must not compete with them.
  (define tr (async-connection-transport (session-async c)))
  (let loop ()
    (define taken
      (and (not (host-loop-of (session-host c)))
           (not (session-released? c))
           (call-with-host (session-host c)
                           (lambda () (and (not (session-released? c)) (take-frame! c))))))
    (cond
      [(not taken) #t]
      [(evt? taken)
       (define stopped (outbound-stopped-evt (session-outbound c)))
       (and (not (eq? (park 'session-write taken stopped) stopped)) (loop))]
      [(failed-take? taken)
       (end-failed-take! c (failed-take-error taken))
       #f]
      [else
       ;; A taken frame can make room for calls the session held, and the next
       ;; action drain runs them. The write below can park for as long as the
       ;; partner does not read, so wake whoever drains this Host before it.
       (host-bump-progress! (session-host c))
       (for ([part (in-list taken)])
         ((async-transport-write-frame! tr) part))
       ((async-transport-flush! tr))
       (set-box! (session-frame-in-hand? c) #f)
       (loop)])))
