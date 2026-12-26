#lang racket/base
;; A Host that runs out of memory while it takes a chunk. Its Context draws from an
;; allocator this file owns, so the Host itself refuses the chunk. The same chunk is fed
;; again, and the call it carries is answered.

(require ffi/unsafe
         "../../glowcap.rkt"
         "../../private/host.rkt"
         "../../private/constants.rkt"
         (only-in "../../private/lib-resolve.rkt" open-glowcap-archive)
         (only-in "../../private/session/state.rkt" session-ptr)
         "support.rkt")

(define current-memory-retry-ms (test-hook "action.rkt" 'current-memory-retry-ms))
(define current-context-new (test-hook "host.rkt" 'current-context-new))
(define host-feed-bytes (test-hook "pump.rkt" 'host-feed-bytes))
(define library-feed (unbox host-feed-bytes))

(define posix-memalign
  (get-ffi-obj "posix_memalign" #f (_fun (out : (_ptr o _pointer)) _size _size -> (rc : _int)
                                         -> (and (zero? rc) out))))
(define libc-free (get-ffi-obj "free" #f (_fun _pointer -> _void)))

;; While `short?` holds, the allocator has nothing to give.
(define short? #f)
(define withheld 0)
(define (allocate _user size alignment)
  (cond
    [short? (set! withheld (add1 withheld)) #f]
    [else (posix-memalign (max alignment (ctype-sizeof _pointer)) size)]))
(define (release _user ptr _size _alignment) (libc-free ptr))

(define-cstruct _GlowcapAllocator
  ([alloc (_fun _pointer _size _size -> _pointer)]
   [free (_fun _pointer _pointer _size _size -> _void)]
   [user-data _pointer]))
(define context-new-with-allocator
  (get-ffi-obj "glowcap_context_new_with_allocator" (open-glowcap-archive "glowcap_ocapn")
               (_fun _GlowcapAllocator-pointer (out : (_ptr o _pointer)) -> (rc : _int32)
                     -> (values rc out))))
(define allocator (make-GlowcapAllocator allocate release #f))

(define feed-retry-ms 20)
(define r
  (parameterize ([current-context-new (lambda () (context-new-with-allocator allocator))])
    (open-rig (lambda (exporter) (host-publish exporter "echo" (lambda (_method n) n))))))
(define echo (fetch-while-serving (rig-dialed r) (rig-accepted r) "echo"))
(define-values (serving served)
  (parameterize ([current-memory-retry-ms feed-retry-ms]) (serve-accepted r)))
(sync-idle!)

;; The accepting Host has no memory for the first three chunks it is fed.
(define refused '())
(define unexpected '())
(define accepting (session-ptr (rig-accepted r)))
(set-box! host-feed-bytes
          (lambda (ptr bytes len)
            (cond
              [(and (ptr-equal? ptr accepting) (< (length refused) 3))
               (set! short? #t)
               (define rc (library-feed ptr bytes len))
               (set! short? #f)
               (cond
                 [(= rc ERR-INTERNAL)
                  (set! refused (cons (current-inexact-monotonic-milliseconds) refused))]
                 [(not (= rc OK)) (set! unexpected (cons rc unexpected))])
               rc]
              [else (library-feed ptr bytes len)])))
(define outcome
  (parameterize ([current-memory-retry-ms feed-retry-ms])
    (within 5 "a call over a chunk the Host had no memory for"
            (lambda () (session-send (rig-dialed r) echo 'echo 7)))))
(set-box! host-feed-bytes library-feed)

(expect (equal? outcome 7) (format "a call whose chunk waited for memory answers: ~s" outcome))
(expect (null? unexpected) (format "a Host with no memory refuses with another code: ~s" unexpected))
(expect (= (length refused) 3) (format "the Host refused ~a chunks" (length refused)))
(expect (>= withheld 3) (format "the allocator withheld ~a requests" withheld))
(for ([later (in-list refused)] [earlier (in-list (cdr refused))])
  (expect (>= (- later earlier) feed-retry-ms)
          (format "a chunk was fed again after ~a ms" (- later earlier))))
(define closed
  (within 5 "a close after a chunk that waited" (lambda () (session-close! (rig-accepted r)))))
(expect (void? closed) (format "a chunk that waited fails no session: ~s" closed))
(define latched (host-take-failures! (session-host (rig-accepted r))))
(expect (null? latched) (format "a chunk that waits is no failure: ~s" latched))
(close-rig! r)
(printf "racket test OK: a Host with no memory for a chunk takes it once memory returns\n")
