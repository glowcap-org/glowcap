#lang racket/base
;; Internal: one client WebSocket (RFC 6455) to a server this process does not
;; trust.
;;
;; The server is a route a peer named, so this module verifies the certificate
;; of a `wss` URL before it sends a request, and refuses an over-limit frame or
;; message from its header, before any of its payload is read. The `rfc6455`
;; package does neither: `ws-connect` checks no certificate, and its reader
;; allocates whatever length a frame announces.
;;
;; `'secure` verifies against `ssl-default-verify-sources`, so a program that
;; pins its own root sets that parameter around the dial.

(require file/sha1
         net/base64
         net/head
         net/url
         openssl
         racket/fixnum
         racket/random
         racket/string
         racket/tcp
         "atomic.rkt")

(provide open-websocket websocket-receive websocket-send! websocket-close!
         websocket-accept-key)

(define OP-CONTINUATION 0)
(define OP-BINARY 2)
(define OP-CLOSE 8)
(define OP-PING 9)
(define OP-PONG 10)
(define CONTROL-PAYLOAD-CAP 125)
(define STATUS-NORMAL #"\3\350") ; 1000, big-endian

;; `max-message` bounds the payload of one message, however many frames carry
;; it. Each lock admits one thread to its direction of the socket. `closing?`
;; holds #t once this side has sent its close frame, and `ended?` once the
;; server's frames are finished or can no longer be told apart.
(struct websocket (in out max-message read-lock write-lock closing? ended?))

;; The most bytes one upgrade response may hold. The server is a route a peer
;; named, so its header section is not trusted to end.
(define UPGRADE-RESPONSE-CAP 16384)

(define (websocket-accept-key key)
  (base64-encode (sha1-bytes (bytes-append key #"258EAFA5-E914-47DA-95CA-C5AB0DC85B11")) #""))

;; Connect to `url` and return the opened websocket. Raises when the server's
;; certificate does not verify, before any request byte is sent, and when the
;; server refuses the upgrade. The caller's custodian owns the socket.
(define (open-websocket url max-message)
  (define tls? (equal? (url-scheme url) "wss"))
  (define host (url-host url))
  (define port (or (url-port url) (if tls? 443 80)))
  (define-values (in out)
    (if tls? (ssl-connect host port 'secure) (tcp-connect host port)))
  (define key (base64-encode (crypto-random-bytes 16) #""))
  (define bracketed (if (string-contains? host ":") (format "[~a]" host) host))
  (define request
    (list (format "GET ~a HTTP/1.1" (resource-string url))
          (format "Host: ~a~a" bracketed (if (url-port url) (format ":~a" port) ""))
          "Connection: Upgrade"
          "Upgrade: WebSocket"
          (format "Sec-WebSocket-Key: ~a" key)
          "Sec-WebSocket-Version: 13"))
  (for ([line (in-list request)]) (fprintf out "~a\r\n" line))
  (write-bytes #"\r\n" out)
  (flush-output out)
  (check-upgrade (read-upgrade-response in) key)
  (websocket in out max-message (make-semaphore 1) (make-semaphore 1) (box #f) (box #f)))

;; The path and query a request line carries.
(define (resource-string address)
  (url->string (struct-copy url address [scheme #f] [user #f] [host #f] [port #f] [fragment #f])))

(define (read-upgrade-response in)
  (define head (open-output-bytes))
  (unless (regexp-match #rx#"\r\n\r\n" in 0 UPGRADE-RESPONSE-CAP head)
    (error 'open-websocket "the server sent no complete upgrade response within ~a bytes"
           UPGRADE-RESPONSE-CAP))
  (bytes-append (get-output-bytes head) #"\r\n\r\n"))

;; Raise unless the response accepts the upgrade `key` asked for.
(define (check-upgrade response key)
  (define status-line (car (regexp-match #rx#"^[^\r\n]*" response)))
  (define (field name) (extract-field name response))
  (define (tokens name)
    (define value (field name))
    (if value
        (map (lambda (token) (string-downcase (string-trim token)))
             (string-split (bytes->string/latin-1 value) ","))
        '()))
  (unless (regexp-match? #rx#"^[^ ]+ 101 " status-line)
    (error 'open-websocket "the server refused the upgrade: ~v" status-line))
  (unless (and (member "websocket" (tokens #"Upgrade"))
               (member "upgrade" (tokens #"Connection")))
    (error 'open-websocket "the server's response does not upgrade to a WebSocket"))
  (define accepted (field #"Sec-WebSocket-Accept"))
  (unless (and accepted (equal? (string-trim (bytes->string/latin-1 accepted))
                                (bytes->string/latin-1 (websocket-accept-key key))))
    (error 'open-websocket "the server's Sec-WebSocket-Accept does not answer the request's key")))

;; Return the next binary message, or eof once the server has closed. Raises
;; when the server breaks the protocol or exceeds `max-message`.
(define (websocket-receive ws)
  (call-with-semaphore
   (websocket-read-lock ws)
   (lambda ()
     (if (unbox (websocket-ended? ws))
         eof
         (with-handlers ([(lambda (error) (not (exn:break? error)))
                          (lambda (error)
                            (set-box! (websocket-ended? ws) #t)
                            ;; Once this side has closed, a server that drops
                            ;; the socket has finished too.
                            (if (unbox (websocket-closing? ws)) eof (raise error)))])
           (define message (read-message ws))
           (when (eof-object? message) (set-box! (websocket-ended? ws) #t))
           message)))))

;; Read frames up to the end of one message. A continued message accumulates in
;; a byte port, so empty fragments retain nothing.
(define (read-message ws)
  (define in (websocket-in ws))
  (let next-frame ([fragments #f])
    (define held (if fragments (file-position fragments) 0))
    (define first-byte (read-byte in))
    (cond
      [(and (eof-object? first-byte) (not fragments)) eof]
      [else
       (define flags (whole first-byte))
       (define final? (bitwise-bit-set? flags 7))
       (define opcode (bitwise-and flags 15))
       (define control? (>= opcode OP-CLOSE))
       (unless (zero? (bitwise-and flags #x70))
         (refuse "the server set a reserved frame bit"))
       (define length-byte (whole (read-byte in)))
       (when (bitwise-bit-set? length-byte 7)
         (refuse "the server masked a frame"))
       (define length
         (case length-byte
           [(126) (integer-bytes->integer (read-exactly in 2) #f #t)]
           [(127) (integer-bytes->integer (read-exactly in 8) #f #t)]
           [else length-byte]))
       (cond
         [control?
          (unless (and final? (<= length CONTROL-PAYLOAD-CAP))
            (refuse "the server sent a malformed control frame"))
          (define payload (read-exactly in length))
          (cond
            [(= opcode OP-CLOSE) (send-close! ws) eof]
            [(= opcode OP-PING) (send-frame! ws OP-PONG payload 0 length) (next-frame fragments)]
            [(= opcode OP-PONG) (next-frame fragments)]
            [else (refuse "the server sent an unknown opcode ~a" opcode)])]
         [else
          (unless (= opcode (if fragments OP-CONTINUATION OP-BINARY))
            (refuse "the server sent opcode ~a where a binary message ~a"
                    opcode (if fragments "continues" "starts")))
          (when (> (+ held length) (websocket-max-message ws))
            (refuse "the server announced a message above the ~a-byte bound"
                    (websocket-max-message ws)))
          (define payload (read-exactly in length))
          (cond
            [(and final? (not fragments)) payload]
            [else
             (define message (or fragments (open-output-bytes)))
             (write-bytes payload message)
             (if final? (get-output-bytes message #t) (next-frame message))])])])))

(define (refuse format-string . arguments)
  (error 'websocket-receive (apply format format-string arguments)))

(define (whole value)
  (if (eof-object? value) (refuse "the server ended the stream inside a frame or message") value))

(define (read-exactly in length)
  (define payload (whole (if (zero? length) #"" (read-bytes length in))))
  (unless (= (bytes-length payload) length) (whole eof))
  payload)

;; Send bytes `start` up to `end` of `payload` as one binary message.
(define (websocket-send! ws payload [start 0] [end (bytes-length payload)])
  (when (unbox (websocket-closing? ws))
    (error 'websocket-send! "the WebSocket is closed"))
  (send-frame! ws OP-BINARY payload start end))

;; One final frame, masked as a client must. The masked copy is the only one.
(define (send-frame! ws opcode payload start end)
  (define length (- end start))
  (define key (crypto-random-bytes 4))
  (define header
    (bytes-append (bytes (bitwise-ior #x80 opcode))
                  (cond
                    [(< length 126) (bytes (bitwise-ior #x80 length))]
                    [(< length 65536) (bytes-append #"\376" (integer->integer-bytes length 2 #f #t))]
                    [else (bytes-append #"\377" (integer->integer-bytes length 8 #f #t))])
                  key))
  (define masked (make-bytes length))
  (for ([i (in-range length)])
    (bytes-set! masked i (fxxor (bytes-ref payload (fx+ start i))
                                (bytes-ref key (fxand i 3)))))
  (define out (websocket-out ws))
  (call-with-semaphore
   (websocket-write-lock ws)
   (lambda ()
     (write-bytes header out)
     (write-bytes masked out)
     (flush-output out))))

(define (send-close! ws)
  (when (box-cas-strong! (websocket-closing? ws) #f #t)
    (send-frame! ws OP-CLOSE STATUS-NORMAL 0 (bytes-length STATUS-NORMAL))))

;; Send the close frame, read until the server answers it, and close the
;; socket. Reading on keeps the kernel from resetting a connection whose last
;; written bytes the server has yet to take. A server that never answers holds
;; this call until the owner of the socket's custodian ends it.
(define (websocket-close! ws)
  (dynamic-wind
   void
   (lambda ()
     ;; tolerant: a server that takes no close frame is already gone, and every
     ;; message sent before it was written.
     (with-handlers ([exn:fail? void])
       (unless (unbox (websocket-ended? ws)) (send-close! ws)))
     (let drain ()
       (unless (eof-object? (websocket-receive ws)) (drain))))
   (lambda ()
     (close-input-port (websocket-in ws))
     (close-output-port (websocket-out ws)))))
