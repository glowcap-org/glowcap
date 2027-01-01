#lang racket/base
;; glowcap/tcp: the blocking TCP transport for the glowcap Racket binding.
;;
;; This module is libglowcap_net_transport_tcp's binding, the explicit
;; netlayer/listener/connection handles for cleartext, loopback-grade TCP. Its
;; private loader (`private/ffi-tcp.rkt`) opens ONLY that archive. It builds
;; on the core value and error machinery in `glowcap.rkt` through the shared
;; transport seam (`private/seam.rkt`). The two archives share the frame
;; layout but no symbol, so a TCP consumer composes the two modules:
;;
;;   (require "glowcap.rkt")
;;   (require "glowcap-tcp.rkt")
;;
;;   (define nl (make-netlayer))
;;   (define lst (netlayer-listen nl "127.0.0.1" 0))
;;   (define cn (netlayer-connect nl "127.0.0.1" (listener-port lst)))
;;   (connection-write-frame! cn frame) ; the embedder shuttles whole frames
;;
;; This is the explicit blocking handle for the I/O backend: the embedder reads
;; a frame, feeds it to its byte-fed connection, and writes what the feed
;; drains back. The scheduler-friendly application path composes `tcp-provider`
;; or `tcp-connector` into a Runtime; this module also exposes the direct C-ABI
;; netlayer beneath it.
;;
;; Reading and writing a frame runs on an OS thread of its own, so it parks only
;; the Racket thread that asked, and releasing the connection from another thread
;; ends it. A Racket built without OS threads runs the call on the place's thread,
;; and then it stops the whole place. A connect always runs on the place's thread
;; and stops the place until the socket answers.

(require ffi/unsafe
         ffi/unsafe/atomic
         ffi/unsafe/port
         "private/constants.rkt"
         "private/ffi-tcp.rkt"
         "private/locator.rkt"
         "private/socket-address.rkt"
         "private/tcp-config.rkt"
         (only-in "private/tcp-provider.rkt"
                  tcp-provider tcp-connector)
         (only-in "private/tcp-listen.rkt"
                  server? server-host server-locator server-uri server-port
                  server-close! accept listen listen-clear-keyed-tcp listen-noise-tcp)
         "private/ffi-parent.rkt"
         "private/off-place.rkt"
         "private/seam.rkt"
         (only-in "private/turn.rkt" call-waiting refuse-wait-in-turn))

(provide TCP-PROFILE-TCP TCP-PROFILE-CLEAR-KEYED-TCP TCP-PROFILE-NOISE-TCP
         tcp-address-designator tcp-locator clear-keyed-tcp-locator noise-tcp-locator
         tcp-provider tcp-connector
         make-tcp-keepalive (struct-out tcp-keepalive)
         make-tcp-stream-options (struct-out tcp-stream-options)
         make-tcp-config (struct-out tcp-config)
         make-tcp-options
         server? server-host server-locator server-uri server-port server-close!
         accept listen listen-clear-keyed-tcp listen-noise-tcp
         make-netlayer netlayer-release! netlayer-listen netlayer-connect
         listener-port listener-readiness-fd listener-accept listener-release!
         connection-read-frame connection-write-frame! connection-release!
         tcp-last-error)

(define (tcp-locator host port)
  (locator TRANSPORT-TCP (tcp-address-designator host port) (hash) 'boolean-false))

(define (clear-keyed-tcp-locator designator host port)
  (locator TRANSPORT-CLEAR-KEYED-TCP designator
           (hash HINT-DIRECT-ADDRESSES (tcp-address-designator host port)) 'map))

(define (noise-tcp-locator designator host port)
  (locator TRANSPORT-NOISE-TCP designator
           (hash HINT-DIRECT-ADDRESSES (tcp-address-designator host port)) 'map))

;; (tcp-last-error) -> the calling thread's last error message from the TCP
;; transport archive (`libglowcap_net_transport_tcp`), or #f. The transport keeps
;; its own thread-local slot, so a tcp call's diagnostic is read here and never
;; from the ocapn family's `last-error`. Query the length first (NULL buffer),
;; then read.
(define (tcp-last-error) (read-last-error glowcap_tcp_last_error))

;; Raise the shared typed `exn:fail:glowcap` for a non-OK tcp code, reading this
;; archive's own last-error rather than the unrelated ocapn-family one.
(define (check/tcp code) (check-with code tcp-last-error))

(struct netlayer (owner))
(struct listener (handle fd accepts closing netlayer) #:mutable)
;; A frame call holds its lane while it runs in C, as `off-place.rkt` describes.
(struct connection (handle read-lane write-lane netlayer) #:mutable)

(define (netlayer-forget! nl child)
  (ffi-parent-forget! (netlayer-owner nl) child))

(define (make-netlayer [config (make-tcp-config)])
  (define c-config (tcp-config->c config))
  (call-as-atomic ; the handle has its owner before a break or kill can land
   (lambda ()
     (define-values (rc h) (glowcap_tcp_netlayer_new c-config))
     (check/tcp rc)
     (define nl
       (netlayer
        (make-ffi-parent h glowcap_tcp_netlayer_release
                            glowcap_tcp_netlayer_shutdown)))
     (register-transport-finalizer! nl "tcp-netlayer.finalize" netlayer-release!)
     nl)))

(define (netlayer-release! nl)
  (ffi-parent-release! (netlayer-owner nl)))

(define (netlayer-listen nl host [port 0])
  (define bs (string->bytes/utf-8 host))
  (define lst
    (ffi-parent-open-child
     (netlayer-owner nl) 'netlayer-listen
     (lambda (parent-handle)
       (define-values (rc h)
         (glowcap_tcp_listen parent-handle (pin-immobile bs) (bytes-length bs) port))
       (check/tcp rc)
       (define-values (fd-rc fd) (glowcap_tcp_listener_readiness_fd h))
       (with-handlers ([exn? (lambda (e) (glowcap_tcp_listener_release h) (raise e))])
         (check/tcp fd-rc))
       (listener h fd (box 0) (make-semaphore 0) nl))
     listener-release!))
  (register-transport-finalizer! lst "tcp-listener.finalize" listener-release!)
  lst)

(define (netlayer-connect nl host port [codec 'syrup] [max-frame RAW-TRANSPORT-DEFAULT-FRAME-CAP]
                          #:options [options #f])
  (define bs (string->bytes/utf-8 host))
  (define cn
    (call-waiting
     'netlayer-connect
     (lambda ()
       (ffi-parent-open-child
        (netlayer-owner nl) 'netlayer-connect
        (lambda (parent-handle)
          (define-values (rc h)
            (glowcap_tcp_connect parent-handle (pin-immobile bs) (bytes-length bs)
                                 port (optional-tcp-stream-options->c options)
                                 (codec-id codec) max-frame))
          (check/tcp rc)
          (connection h (make-lane) (make-lane) nl))
        connection-release!))))
  (register-transport-finalizer! cn "tcp-connection.finalize" connection-release!)
  cn)

(define (listener-port lst)
  (define-values (rc port) (glowcap_tcp_listener_port (listener-handle lst)))
  (check/tcp rc)
  port)

(define (listener-readiness-fd lst)
  (or (listener-fd lst) (error 'listener-readiness-fd "listener is closed")))

(define (listener-accept lst [codec 'syrup] [max-frame RAW-TRANSPORT-DEFAULT-FRAME-CAP]
                         #:options [options #f])
  (define nl (listener-netlayer lst))
  (ffi-parent-accept-child
   (netlayer-owner nl) 'listener-accept
   #:accepts (listener-accepts lst)
   #:closing (listener-closing lst)
   #:readiness-fd (lambda () (listener-readiness-fd lst))
   #:accept
   (lambda ()
     (define-values (rc h)
       (glowcap_tcp_accept_ready (listener-handle lst)
                                 (optional-tcp-stream-options->c options)
                                 (codec-id codec) max-frame))
     (and (not (= rc WOULD-BLOCK))
          (begin (check/tcp rc)
                 (connection h (make-lane) (make-lane) nl))))
   #:release connection-release!
   #:finalizer "tcp-connection.finalize"))

;; Closing wakes every parked accepter. An accept is one atomic section, so none
;; is under way when the release runs in another.
(define (listener-release! lst)
  (when (listener-handle lst)
    (semaphore-post (listener-closing lst))
    (call-as-atomic
     (lambda ()
       (define h (listener-handle lst))
       (when h
         (glowcap_tcp_listener_shutdown h)
         ;; rktio registrations are per descriptor and re-armed by each 'read
         ;; call. Remove the registration before FFI release closes the
         ;; borrowed fd.
         (unsafe-file-descriptor->semaphore (listener-readiness-fd lst) 'remove)
         (set-listener-handle! lst #f)
         (set-listener-fd! lst #f)
         (glowcap_tcp_listener_release h))))
    (netlayer-forget! (listener-netlayer lst) lst)))

;; Park the calling thread for one whole frame's bytes, or `eof` on a graceful end
;; of stream. Other threads in the place keep running.
(define (connection-read-frame cn)
  (call-with-values
   (lambda ()
     (glowcap_tcp_conn_begin_read_frame
      (connection-read-lane cn)
      (live-handle 'connection-read-frame cn)
      glowcap_managed_frame_release
      (lambda (code diagnostic) (check-with code (lambda () diagnostic)))))
   await-call))

(define (connection-write-frame! cn frame)
  (define-values (code diagnostic)
    (glowcap_tcp_conn_write_frame (connection-write-lane cn)
                                  (live-handle 'connection-write-frame! cn)
                                  frame))
  (check-with code (lambda () diagnostic)))

;; Answers the FFI handle, or raises once it is released.
(define ((live-handle who cn))
  (or (connection-handle cn) (error who "connection is closed")))

;; Shutdown ends a read or write in progress. The handle is freed once both lanes
;; are idle, so no C call still uses it. Shutdown reads the handle and uses it in
;; one atomic section, so a second releaser cannot free it in between.
(define (connection-release! cn)
  (refuse-wait-in-turn 'connection-release!)
  (when (connection-handle cn)
    (define shutdown-failure #f)
    (define release-failure #f)
    ;; The check reads the archive's last error, so it shares the call's section.
    (with-handlers ([exn:fail? (lambda (raised) (set! shutdown-failure raised))])
      (call-as-atomic
       (lambda ()
         (define h (connection-handle cn))
         (when h (check/tcp (glowcap_tcp_conn_shutdown h))))))
    (with-handlers ([exn:fail? (lambda (raised) (set! release-failure raised))])
      (call-when-idle
       (list (connection-read-lane cn) (connection-write-lane cn))
       (lambda ()
         (define h (connection-handle cn))
         (when h
           (set-connection-handle! cn #f)
           (check/tcp (glowcap_tcp_conn_release h))))))
    (netlayer-forget! (connection-netlayer cn) cn)
    (raise-retained-failures shutdown-failure release-failure)))
