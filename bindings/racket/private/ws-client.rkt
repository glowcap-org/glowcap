#lang racket/base
;; Internal: open one client WebSocket, verifying the server of a `wss` URL.
;;
;; `ws-connect` from net/rfc6455 calls `ssl-connect` with its default protocol,
;; which checks neither the certificate nor the host name, and offers no way to
;; pass another. So this module owns the connection and the HTTP upgrade, and
;; hands the opened ports to that package's framing.
;;
;; `'secure` verifies against `ssl-default-verify-sources`, so a program that
;; pins its own root sets that parameter around the dial.

(require file/sha1
         net/base64
         net/head
         net/url
         openssl
         racket/random
         racket/string
         racket/tcp
         (submod net/rfc6455/conn-api implementation)
         (only-in net/rfc6455/http tokenize-header-value url->resource-string)
         (only-in net/rfc6455/private/connection-manager new-web-server-connection)
         (only-in net/rfc6455/rfc6455/conn rfc6455-conn)
         (only-in net/rfc6455/timeout bump-connection-timeout!))

(provide open-websocket websocket-accept-key)

;; The most bytes one upgrade response may hold. The server is a route a peer
;; named, so its header section is not trusted to end.
(define UPGRADE-RESPONSE-CAP 16384)

(define (websocket-accept-key key)
  (base64-encode (sha1-bytes (bytes-append key #"258EAFA5-E914-47DA-95CA-C5AB0DC85B11")) #""))

;; Connect to `url` and return the opened connection. Raises when the server's
;; certificate does not verify, before any request byte is sent, and when the
;; server refuses the upgrade. The caller's custodian owns the socket.
(define (open-websocket url)
  (define tls? (equal? (url-scheme url) "wss"))
  (define host (url-host url))
  (define port (or (url-port url) (if tls? 443 80)))
  (define-values (in out)
    (if tls? (ssl-connect host port 'secure) (tcp-connect host port)))
  (define key (base64-encode (crypto-random-bytes 16) #""))
  (define bracketed (if (string-contains? host ":") (format "[~a]" host) host))
  (define request
    (list (format "GET ~a HTTP/1.1" (url->resource-string url))
          (format "Host: ~a~a" bracketed (if (url-port url) (format ":~a" port) ""))
          "Connection: Upgrade"
          "Upgrade: WebSocket"
          (format "Sec-WebSocket-Key: ~a" key)
          "Sec-WebSocket-Version: 13"))
  (for ([line (in-list request)]) (fprintf out "~a\r\n" line))
  (write-bytes #"\r\n" out)
  (flush-output out)
  (define status-line (check-upgrade (read-upgrade-response in) key))
  (define connection (new-web-server-connection in out))
  (ws-conn-start!
   (rfc6455-conn #f #f #f status-line '() in out
                 (lambda () (bump-connection-timeout! connection))
                 (ws-read-thread) (void) #t)))

(define (read-upgrade-response in)
  (define head (open-output-bytes))
  (unless (regexp-match #rx#"\r\n\r\n" in 0 UPGRADE-RESPONSE-CAP head)
    (error 'open-websocket "the server sent no complete upgrade response within ~a bytes"
           UPGRADE-RESPONSE-CAP))
  (bytes-append (get-output-bytes head) #"\r\n\r\n"))

;; Return the response's status line once it accepts the upgrade `key` asked for.
(define (check-upgrade response key)
  (define status-line (car (regexp-match #rx#"^[^\r\n]*" response)))
  (define (field name) (extract-field name response))
  (unless (regexp-match? #rx#"^[^ ]+ 101 " status-line)
    (error 'open-websocket "the server refused the upgrade: ~v" status-line))
  (unless (and (member "websocket" (tokenize-header-value (field #"Upgrade")))
               (member "upgrade" (tokenize-header-value (field #"Connection"))))
    (error 'open-websocket "the server's response does not upgrade to a WebSocket"))
  (define accepted (field #"Sec-WebSocket-Accept"))
  (unless (and accepted (equal? (string-trim (bytes->string/latin-1 accepted))
                                (bytes->string/latin-1 (websocket-accept-key key))))
    (error 'open-websocket "the server's Sec-WebSocket-Accept does not answer the request's key"))
  status-line)
