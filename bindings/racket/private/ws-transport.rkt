#lang racket/base
;; The WebSocket byte transport for the keyed-relay rendezvous dial (ADR-0034).
;;
;; A keyed-relay peer holds an inbound socket at a relay under its key
;; designator; the dialer opens the relay's rendezvous leg and the keyed OCapN
;; handshake runs end to end over it. This module adapts one client WebSocket
;; (ws-client.rkt) to the `async-transport` record the pump drives: each binary
;; message is one inbound chunk, and the host's stream delimiter owns framing,
;; as over TCP.
;;
;; `websocket-receive` blocks its thread, but `read-some!` must also wait on the pump's
;; wake event. A reader thread bridges the two: it pulls one message and posts
;; it to a synchronous channel, so the adapter never queues an unbounded
;; backlog while the pump is stalled. The put is an event, not
;; `channel-put`: close wins the same wait, so a reader cannot remain blocked
;; forever trying to publish EOF after the pump has stopped consuming.
;;
;; This module loads lazily from the dial path, so a program that never dials
;; a keyed-relay locator never loads the WebSocket client.

(require net/url
         "atomic.rkt"
         "async.rkt"
         "constants.rkt"
         "errors.rkt"
         "ws-client.rkt")

(provide ws-transport)

;; A WebSocket message is a transport chunk and may coalesce several CapTP
;; frames. This bound is independent from DEFAULT-FRAME-CAP.
(define WS-MESSAGE-HIGH-WATER BINDING-WEBSOCKET-MESSAGE-CAP-BYTES)

;; Open a WebSocket and adapt it. `open-timeout-ms` bounds the TCP connect, the
;; TLS handshake and the HTTP upgrade together, and #f or 0 leaves them
;; unbounded. Procedures are injectable only at this private seam so tests can
;; force asynchronous failures without a timing-dependent network peer.
(define (ws-transport url-string
                      #:open-timeout-ms open-timeout-ms
                      #:connect [connect (lambda (url) (open-websocket url WS-MESSAGE-HIGH-WATER))]
                      #:recv [recv websocket-receive]
                      #:send [send websocket-send!]
                      #:close [close websocket-close!])
  ;; The custodian owns the socket and its reader, so shutting it down ends a
  ;; send or close parked on a partner that reads nothing.
  (define connection (make-custodian))
  (define (abort!) (custodian-shutdown-all connection))
  (define c
    (with-handlers ([(lambda (_) #t) (lambda (error) (abort!) (raise error))])
      (open-within connection open-timeout-ms
                   (lambda () (connect (string->url url-string))))))
  (define ch (make-channel))
  (define closed? (box #f))
  (define terminal (box #f))
  (define failure (box #f))
  (define close-signal (make-semaphore 0))
  (define close-requested? (box #f))
  (define close-done (make-semaphore 0))
  (define close-token (gensym 'ws-closed))
  (define close-evt
    (wrap-evt (semaphore-peek-evt close-signal) (lambda (_) close-token)))

  (define (record-failure! error)
    (box-cas-strong! failure #f error)
    (box-cas-strong! terminal #f error)
    (semaphore-post close-signal)
    (unbox failure))

  ;; Closing waits for the server's answer. That wait stays on an owned worker,
  ;; and transport close joins the worker's exact result.
  (define (request-close!)
    (when (box-cas-strong! close-requested? #f #t)
      (thread
       (lambda ()
         (dynamic-wind
          void
          (lambda ()
            (with-handlers ([(lambda (error) (not (exn:break? error)))
                             (lambda (error) (record-failure! error))])
              (close c)))
          (lambda () (semaphore-post close-done)))))))

  (define (stop!)
    (unless (unbox closed?)
      (set-box! closed? #t)
      (box-cas-strong! terminal #f eof)
      (semaphore-post close-signal)
      (request-close!)))

  (define (post! value)
    (define put-token (gensym 'ws-put))
    (define put-evt
      (wrap-evt (channel-put-evt ch value) (lambda (_) put-token)))
    (eq? (sync put-evt close-evt) put-token))

  (define (send-bytes! frame)
    (define length (bytes-length frame))
    (for ([start (in-range 0 length WS-MESSAGE-HIGH-WATER)])
      (send c frame start (min length (+ start WS-MESSAGE-HIGH-WATER)))))

  (define reader
    (thread
     (lambda ()
       (with-handlers ([(lambda (error) (not (exn:break? error)))
                        (lambda (error)
                          (record-failure! error)
                          (stop!))])
         (let loop ()
           (define msg (recv c))
           (cond
             [(eof-object? msg) (stop!)]
             [(post! msg) (loop)]))))))

  (abortable-transport
   send-bytes!
   void
   (lambda (wake-evt)
     (define (deliver value)
       (cond
         [(exn? value) (raise value)]
         [(eof-object? value) eof]
         [else value]))
     (define ready (sync ch (wrap-evt wake-evt (lambda (_) 'woke)) close-evt))
     (cond
       [(eq? ready close-token) (deliver (or (unbox terminal) eof))]
       [(eq? ready 'woke)
        (define again (channel-try-get ch))
        (cond
          [again (deliver again)]
          [(unbox closed?) (deliver (or (unbox terminal) eof))]
          [else 'woke])]
       [else (deliver ready)]))
   (lambda ()
     (stop!)
     ;; A server that never answers the close frame ends at this bound.
     (unless (sync/timeout (/ BINDING-WEBSOCKET-CLOSE-TIMEOUT-MS 1000)
                           (semaphore-peek-evt close-done))
       (abort!)
       (sync (semaphore-peek-evt close-done)))
     (unless (eq? reader (current-thread)) (thread-wait reader))
     (abort!)
     (define error (unbox failure))
     (when error (raise error)))
   abort!))

;; Run `open` within `timeout-ms`. Its thread and socket belong to
;; `connection`, which the caller shuts down when this raises, so an open
;; parked on a silent server ends with it.
(define (open-within connection timeout-ms open)
  (define outcome #f) ; a thunk that returns the open's value or raises its error
  (define worker
    (parameterize ([current-custodian connection])
      (thread
       (lambda ()
         (set! outcome
               (with-handlers ([(lambda (_) #t) (lambda (error) (lambda () (raise error)))])
                 (define opened (open))
                 (lambda () opened)))))))
  (unless (sync/timeout (and timeout-ms (positive? timeout-ms) (/ timeout-ms 1000)) worker)
    (raise-glowcap 'ws-transport ERR-TIMEOUT
                   "the server did not open the WebSocket within ~a ms" timeout-ms))
  (outcome))

(module+ test
  (require openssl
           rackunit
           racket/list
           racket/runtime-path
           racket/tcp)

  ;; Every write hands on the caller's byte string, uncopied. An oversized one
  ;; goes out as bounded messages, each a range of it.
  (define release-reader (make-semaphore 0))
  (define sent '())
  (define transport
    (ws-transport
     "ws://copy.test/"
     #:open-timeout-ms #f
     #:connect (lambda (_url) 'fake-websocket)
     #:recv (lambda (_connection)
              (sync release-reader)
              eof)
     #:send (lambda (_connection bytes start end)
              (set! sent (cons (list bytes start end) sent)))
     #:close (lambda (_connection) (semaphore-post release-reader))))
  ;; Only one branch can fire in each wait. A choice returns the winning
  ;; branch's value, which differs from the event passed to the transport.
  (define read-some! (async-transport-read-some! transport))
  (define progress (semaphore-peek-evt (make-semaphore 1)))
  (check-eq? (read-some! (choice-evt progress never-evt)) 'woke)
  (check-eq? (read-some! (choice-evt never-evt (alarm-evt 0))) 'woke)
  (define ordinary #"ordinary")
  ((async-transport-write-frame! transport) ordinary)
  (check-eq? (caar sent) ordinary)
  (define oversized (make-bytes (+ WS-MESSAGE-HIGH-WATER 7)))
  ((async-transport-write-frame! transport) oversized)
  (define messages (reverse (take sent 2)))
  (check-equal? (map cdr messages)
                (list (list 0 WS-MESSAGE-HIGH-WATER)
                      (list WS-MESSAGE-HIGH-WATER (bytes-length oversized))))
  (check-true (andmap (lambda (message) (eq? (car message) oversized)) messages))
  ((async-transport-close! transport))

  ;; A read exception is not EOF. Close joins the worker and keeps that first
  ;; failure ahead of a later close refusal on every observation.
  (define read-failure
    (exn:fail "WebSocket receive failed" (current-continuation-marks)))
  (define close-failure
    (exn:fail "WebSocket close failed" (current-continuation-marks)))
  (define failed
    (ws-transport
     "ws://failure.invalid/"
     #:open-timeout-ms #f
     #:connect (lambda (_url) 'fake-websocket)
     #:recv (lambda (_connection) (raise read-failure))
     #:send (lambda (_connection _bytes _start _end) (void))
     #:close (lambda (_connection) (raise close-failure))))
  (check-eq?
   (with-handlers ([exn:fail? values])
     ((async-transport-read-some! failed) (make-semaphore 0))
     #f)
   read-failure)
  (check-eq?
   (with-handlers ([exn:fail? values])
     ((async-transport-close! failed))
     #f)
   read-failure)
  (check-eq?
   (with-handlers ([exn:fail? values])
     ((async-transport-close! failed))
     #f)
   read-failure)

  ;; A send and a close parked on an unread socket both end at the abort.
  (define unread-socket #f)
  (define (wait-for-socket _connection)
    (sync unread-socket)
    (error 'test "the socket closed"))
  (define unread
    (ws-transport
     "ws://unread.test/"
     #:open-timeout-ms #f
     #:connect (lambda (_url)
                 (set! unread-socket (thread (lambda () (sync never-evt))))
                 'fake-websocket)
     #:recv (lambda (_connection)
              (sync unread-socket)
              eof)
     #:send (lambda (connection _bytes _start _end)
              (wait-for-socket connection))
     #:close wait-for-socket))
  (define (parked-on operation)
    (thread
     (lambda ()
       (check-exn #rx"the socket closed" operation))))
  (define parked
    (list (parked-on (lambda () ((async-transport-write-frame! unread) #"frame")))
          (parked-on (async-transport-close! unread))))
  (check-false (apply sync/timeout 0.05 parked))
  ((abortable-transport-abort! unread))
  (for ([operation (in-list parked)])
    (check-not-false (sync/timeout 5 operation)))

  ;; A `wss` dial verifies the server's certificate and name before it sends a
  ;; request, however the route spells its scheme. The fixture certificate names
  ;; `localhost` and is signed by the fixture root.
  (define-runtime-path tls-fixtures "../../../test/net/fixtures")
  (define (fixture name) (build-path tls-fixtures name))
  (define tls-listener (ssl-listen 0 5 #t "127.0.0.1"))
  (ssl-load-certificate-chain! tls-listener (fixture "tls_server.pem"))
  (ssl-load-private-key! tls-listener (fixture "tls_server.key"))
  (define tcp-listener (tcp-listen 0 5 #t "127.0.0.1"))
  (define (listener-port addresses listener)
    (define-values (_host port _peer _peer-port) (addresses listener #t))
    port)
  (define tls-port (listener-port ssl-addresses tls-listener))
  (define tcp-port (listener-port tcp-addresses tcp-listener))
  (define upgrades 0)
  ;; Answer each upgrade, then run `converse` on the socket.
  (define (serve accept listener converse)
    (thread
     (lambda ()
       (let loop ()
         (with-handlers ([exn:fail? void])
           (define-values (in out) (accept listener))
           (define key (cadr (regexp-match #rx#"Sec-WebSocket-Key: ([^\r]*)\r\n.*?\r\n\r\n" in)))
           (set! upgrades (add1 upgrades))
           (write-bytes (bytes-append #"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n"
                                      #"Connection: Upgrade\r\nSec-WebSocket-Accept: "
                                      (websocket-accept-key key) #"\r\n\r\n")
                        out)
           (flush-output out)
           (converse in out)
           (flush-output out))
         (loop)))))
  (define (say-hi _in out) (write-bytes #"\202\2hi" out))
  (define servers (list (serve ssl-accept tls-listener say-hi)
                        (serve tcp-accept tcp-listener (lambda (in out) (tcp-conversation in out)))))
  (define tcp-conversation say-hi)
  (define (first-message url)
    (define opened (ws-transport url #:open-timeout-ms 5000))
    (begin0 ((async-transport-read-some! opened)
             (alarm-evt (+ (current-inexact-milliseconds) 5000)))
      ((abortable-transport-abort! opened))))
  (define (tls-url scheme host) (format "~a://~a:~a/relay" scheme host tls-port))
  (for ([scheme (in-list '("wss" "WSS"))])
    (check-exn #rx"certificate verify failed"
               (lambda () (first-message (tls-url scheme "localhost")))
               "an untrusted root is refused")
    (parameterize ([ssl-default-verify-sources (list (fixture "tls_root.pem"))])
      (check-exn #rx"certificate verify failed"
                 (lambda () (first-message (tls-url scheme "127.0.0.1")))
                 "a certificate for another name is refused")))
  (check-equal? upgrades 0 "a refused server saw a request")
  (parameterize ([ssl-default-verify-sources (list (fixture "tls_root.pem"))])
    (check-equal? (first-message (tls-url "wss" "localhost")) #"hi"))
  (define tcp-url (format "ws://127.0.0.1:~a/relay" tcp-port))
  (check-equal? (first-message tcp-url) #"hi")

  ;; Speak as a server would over one socket, and take the first message.
  (define (message-after . frames)
    (set! tcp-conversation (lambda (_in out) (write-bytes (apply bytes-append frames) out)))
    (first-message tcp-url))
  (define (header first-byte length)
    (bytes-append (bytes first-byte 127) (integer->integer-bytes length 8 #f #t)))
  (check-equal? (message-after #"\2\1h" #"\211\1p" #"\0\0" #"\200\1i") #"hi"
                "a control frame may sit between fragments")
  (define full (make-bytes WS-MESSAGE-HIGH-WATER 7))
  (check-equal? (message-after (header #x82 (bytes-length full)) full) full)
  ;; Each of these servers stops after the header it sends and keeps the socket
  ;; open, so only a refusal made from the header answers at all.
  (for ([frames (in-list (list (list (header #x82 (add1 WS-MESSAGE-HIGH-WATER)))
                               (list (header #x82 (sub1 (expt 2 63))))
                               (list #"\2\1h" (header #x80 WS-MESSAGE-HIGH-WATER))))])
    (check-exn #rx"above the 1048576-byte bound" (lambda () (apply message-after frames))))
  (check-exn #rx"malformed control frame" (lambda () (message-after (header #x89 126))))
  (check-exn #rx"malformed control frame" (lambda () (message-after #"\11\0")))
  (check-exn #rx"reserved frame bit" (lambda () (message-after #"\302\0")))
  (check-exn #rx"masked a frame" (lambda () (message-after #"\202\200")))
  (check-exn #rx"opcode 1 where a binary message starts" (lambda () (message-after #"\201\0")))
  (check-exn #rx"opcode 2 where a binary message continues"
             (lambda () (message-after #"\2\1h" #"\202\1i")))

  ;; What this side sends is masked and arrives whole at every length form, and
  ;; its close frame is answered before the socket closes.
  (define heard (make-channel))
  (define (read-client-frame in)
    (define first-byte (read-byte in))
    (define short (- (read-byte in) 128))
    (define length
      (case short
        [(126) (integer-bytes->integer (read-bytes 2 in) #f #t)]
        [(127) (integer-bytes->integer (read-bytes 8 in) #f #t)]
        [else short]))
    (define key (read-bytes 4 in))
    (define payload (if (zero? length) #"" (read-bytes length in)))
    (cons first-byte
          (apply bytes (for/list ([byte (in-bytes payload)] [mask (in-cycle key)])
                         (bitwise-xor byte mask)))))
  (set! tcp-conversation
        (lambda (in out)
          (for ([_ (in-range 4)]) (channel-put heard (read-client-frame in)))
          (write-bytes #"\210\0" out)))
  (define sending (ws-transport tcp-url #:open-timeout-ms 5000))
  (for ([length (in-list '(5 300 70000))])
    (define payload (apply bytes (for/list ([i (in-range length)]) (modulo i 251))))
    ((async-transport-write-frame! sending) payload)
    (check-equal? (sync/timeout 5 heard) (cons #x82 payload)))
  (define closing (thread (async-transport-close! sending)))
  (check-equal? (sync/timeout 5 heard) (cons #x88 #"\3\350"))
  (check-not-false (sync/timeout 5 closing))

  ;; A server that accepts and says nothing ends the open at its deadline, on
  ;; either scheme.
  (define silent-listener (tcp-listen 0 5 #t "127.0.0.1"))
  (for ([scheme (in-list '("ws" "wss"))])
    (check-exn
     (lambda (failure)
       (and (exn:fail:glowcap? failure)
            (= (exn:fail:glowcap-code failure) ERR-TIMEOUT)))
     (lambda ()
       (ws-transport (format "~a://127.0.0.1:~a/" scheme (listener-port tcp-addresses silent-listener))
                     #:open-timeout-ms 50))))
  (tcp-close silent-listener)
  (for-each kill-thread servers)
  (ssl-close tls-listener)
  (tcp-close tcp-listener))
