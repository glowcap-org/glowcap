#lang racket/base
;; One family of the Racket binding's test suite, loadable on its own.

(require racket/random
         "../../glowcap-tcp.rkt"
         "../../private/session.rkt"
         "../../private/session/establish.rkt"
         (only-in "../../private/session/state.rkt" session-released?)
         "../../private/host.rkt"
         "../../private/async.rkt"
         "../../private/constants.rkt"
         "../../private/errors.rkt"
         (only-in "../../private/promise.rkt" session-vow-state)
         "support.rkt")

;; Open one session between two Hosts over the given transports and return its
;; accepted and dialed ends.
(define (establish-pair exporter dialer port accepted-transport dialed-transport)
  (define accepted-ch (make-channel))
  (void
   (thread
    (lambda ()
      (channel-put
       accepted-ch
       (with-handlers ([exn? values])
         (establish-accepted-session exporter "tcp" (format "127.0.0.1:~a" port)
                                     accepted-transport
                                     #:designator-scheme DESIGNATOR-SCHEME-ADDRESS
                                     #:verified-channel-key #f
                                     #:handshake-timeout-ms 5000))))))
  (define dialed
    (establish-dialed-locator-session dialer (tcp-locator "127.0.0.1" port)
                                      dialed-transport
                                      #:verified-channel-key #f
                                      #:handshake-timeout-ms 5000))
  (define accepted (channel-get accepted-ch))
  (when (exn? accepted) (raise accepted))
  (values accepted dialed))

;; ── Two peers over a channel smaller than one frame ──────────────────────────
;; Each pipe holds 64 bytes, so every frame write waits for the partner to
;; read. Each side must keep reading while its own writer waits, or each waits
;; for the other to read: the handshake alone deadlocks. Four concurrent
;; 4096-byte echoes then cross in both directions at once.
(define-values (bp-forward-in bp-forward-out) (make-pipe 64))
(define-values (bp-backward-in bp-backward-out) (make-pipe 64))
(define bp-exporter (make-host (crypto-random-bytes 32)))
(define bp-dialer (make-host (crypto-random-bytes 32)))
(host-publish bp-exporter "echo" (lambda (_method . args) (car args)))
(define-values (bp-accepted bp-dialed)
  (establish-pair bp-exporter bp-dialer 9011
                  (port-transport bp-forward-in bp-backward-out)
                  (port-transport bp-backward-in bp-forward-out)))
(define bp-serving
  (for/list ([c (list bp-accepted bp-dialed)])
    (thread (lambda () (with-handlers ([exn:fail? void]) (session-serve c))))))
(define bp-echo (session-fetch bp-dialed "echo"))
(define bp-replies (make-channel))
(for ([index (in-range 4)])
  (thread
   (lambda ()
     (define payload (make-bytes 4096 index))
     (channel-put bp-replies
                  (with-handlers ([exn? values])
                    (equal? payload (session-send bp-dialed bp-echo 'echo payload)))))))
(define bp-results (for/list ([_ (in-range 4)]) (sync/timeout 10 bp-replies)))
(expect (andmap (lambda (result) (eq? result #t)) bp-results)
        (format "a pipe smaller than a frame carries both directions at once: ~s" bp-results))
(host-close! bp-dialer)
(host-close! bp-exporter)
(for ([t (in-list bp-serving)]) (sync/timeout 5 t))

;; ── A stream that ends while the Host still holds its calls ──────────────────
;; One reply is twice the exporter's high-water mark, so the first call answered
;; holds the ones behind it. The mark still admits the exporter's own small
;; call, which one byte would refuse. The writer waits until its transport
;; closes, so the held calls are still held when the stream ends.
(let ()
  (define-values (calls-in calls-out) (make-pipe))
  (define-values (replies-in replies-out) (make-pipe))
  (define exporter (make-host (crypto-random-bytes 32)))
  (define dialer (make-host (crypto-random-bytes 32)))
  (host-set-session-limits! exporter #:outbound-high-water-bytes 4096)
  (define answered 0)
  (host-publish exporter "bulk"
                (lambda (_method . _args)
                  (set! answered (add1 answered))
                  (make-bytes 8192 7)))
  (host-publish dialer "silent" (lambda (_method . _args) #t))

  (define ports (port-transport calls-in replies-out))
  (define stuck? #f)
  (define transport-closed (make-semaphore 0))
  ;; What the exporter's own unanswered call reads at each transport close.
  (define states-at-close '())
  (define read-call-state void)
  (define-values (accepted dialed)
    (establish-pair
     exporter dialer 9012
     (async-transport
      (lambda (frame)
        (when stuck?
          (sync (semaphore-peek-evt transport-closed))
          (error "the channel closed under a parked write"))
        ((async-transport-write-frame! ports) frame))
      (async-transport-flush! ports)
      (async-transport-read-some! ports)
      (lambda ()
        (set! states-at-close (cons (read-call-state) states-at-close))
        (semaphore-post transport-closed)
        ((async-transport-close! ports))))
     (port-transport replies-in calls-out)))

  ;; Fetch from a partner that serves only until the fetch settles.
  (define (fetch-while-serving c partner name)
    (define serving
      (thread (lambda () (with-handlers ([exn:break? void]) (session-serve partner)))))
    (define fetched (within 5 (format "the fetch of ~a" name) (lambda () (session-fetch c name))))
    (when (exn? fetched) (raise fetched))
    (break-thread serving)
    (expect (sync/timeout 5 serving) "a broken serve returns")
    fetched)
  (define bulk (fetch-while-serving dialed accepted "bulk"))
  (define silent (fetch-while-serving accepted dialed "silent"))

  ;; Nobody reads for the dialer now, so this call stays unanswered.
  (define call (session-send-promise accepted silent 'wait))
  (session-flush! accepted)
  (set! read-call-state (lambda () (session-vow-state call)))
  (set! stuck? #t)
  (for ([_ (in-range 6)]) (session-send-promise dialed bulk 'read))
  (session-flush! dialed)
  (close-output-port calls-out)

  (define served (within 5 "serving a stream that ended" (lambda () (session-serve accepted))))
  (expect (and (exn:fail:glowcap? served)
               (= (exn:fail:glowcap-code served) ERR-SESSION)
               (regexp-match? #rx"ReceivedInputDiscarded" (exn-message served)))
          (format "serve reports the calls its session discarded: ~s" served))
  (expect (< 0 answered 6) (format "the stream ended with calls still held: ~a of 6 ran" answered))
  (expect (= (length states-at-close) 1)
          (format "the transport closes once: ~a" (length states-at-close)))
  (define state (car states-at-close))
  (expect (and (pair? state) (eq? (car state) 'failed))
          (format "the retirement's actions drain before the transport closes: ~s" state))
  (expect (session-released? accepted) "the failed serve releases its session")

  (for ([m (in-list (list dialer exporter))])
    (define closed (within 5 "a Host close after the discarded calls" (lambda () (host-close! m))))
    (expect (void? closed) (format "a Host closes cleanly after the discarded calls: ~s" closed))))

(printf "racket test OK: an ended stream fails serve over the calls its session still held\n")
