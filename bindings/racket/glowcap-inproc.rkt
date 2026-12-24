#lang racket/base
;; glowcap/inproc: the socket-free in-process transport for the Racket binding.
;;
;; This module is libglowcap_net_transport_inproc's binding, the in-process
;; sibling of the TCP connections (`glowcap-tcp.rkt`). Two sessions in one
;; process are wired by pipes, with no kernel transport. The listener exposes a
;; wake descriptor for scheduler integration; no application bytes flow through
;; it. Its private loader (`private/ffi-inproc.rkt`) opens ONLY that archive.
;; It builds on the core value and error machinery in `glowcap.rkt` through the
;; shared transport seam (`private/seam.rkt`) with the same frame layout and no
;; shared symbol:
;;
;;   (require "glowcap.rkt")
;;   (require "glowcap-inproc.rkt")
;;
;;   (define nl (make-inproc-netlayer))
;;   (define lst (inproc-netlayer-listen nl "rendezvous"))
;;   (define cn (inproc-netlayer-connect nl "rendezvous"))
;;
;; A listener binds to a string designator (any opaque token, not a host:port)
;; and a dialer names that designator. The embedder shuttles whole frames over
;; the pipe as with TCP. In-process only.

(require ffi/unsafe
         ffi/unsafe/atomic
         ffi/unsafe/port
         "private/constants.rkt"
         "private/ffi-inproc.rkt"
         "private/locator.rkt"
         (only-in "private/errors.rkt" raise-after-cleanups)
         "private/ffi-parent.rkt"
         "private/off-place.rkt"
         (only-in "private/turn.rkt" refuse-wait-in-turn)
         "private/seam.rkt"
         "private/transport.rkt")

(provide inproc-locator inproc-connector
         make-inproc-netlayer inproc-netlayer-release!
         inproc-netlayer-listen inproc-netlayer-connect
         inproc-listener-readiness-fd inproc-listener-accept inproc-listener-release!
         inproc-connection-read-frame inproc-connection-write-frame! inproc-connection-release!
         inproc-last-error)

(define (inproc-locator designator)
  (locator TRANSPORT-INPROC designator (hash) 'boolean-false))

;; (inproc-last-error) -> the calling thread's last error message from the
;; in-process transport archive (`libglowcap_net_transport_inproc`), or #f. The
;; transport keeps its own thread-local slot, so an inproc call's diagnostic is
;; read here and never from the ocapn family's `last-error`. Query the length
;; first (NULL buffer), then read.
(define (inproc-last-error) (read-last-error glowcap_inproc_last_error))

;; Raise the shared typed `exn:fail:glowcap` for a non-OK inproc code, reading
;; this archive's own last-error rather than the unrelated ocapn-family one.
(define (check/inproc code) (check-with code inproc-last-error))

(struct inproc-netlayer (owner))
(struct inproc-listener (handle fd accepts closing netlayer) #:mutable)
(struct inproc-connection (handle read-lane netlayer) #:mutable)

(define (inproc-netlayer-forget! nl child)
  (ffi-parent-forget! (inproc-netlayer-owner nl) child))

;; A designator is any opaque token; accept a string and pass its bytes.
(define (designator-bytes designator)
  (if (bytes? designator) designator (string->bytes/utf-8 designator)))

(define (make-inproc-netlayer)
  (call-as-atomic ; the handle has its owner before a break or kill can land
   (lambda ()
     (define-values (rc h) (glowcap_inproc_netlayer_new))
     (check/inproc rc)
     (define nl (inproc-netlayer (make-ffi-parent h glowcap_inproc_netlayer_release)))
     (register-transport-finalizer! nl "inproc-netlayer.finalize" inproc-netlayer-release!)
     nl)))

;; A Host connector that dials designators `nl` listens on. The caller keeps
;; `nl` and releases it after the sessions it carried.
(define (inproc-connector nl)
  (make-byte-connector
   (list TRANSPORT-INPROC)
   (lambda (m loc handshake-timeout-ms _introducer pending-dial)
     (define cn #f)
     (define (close!)
       (when cn (inproc-connection-release! cn) (set! cn #f)))
     (with-handlers ([(lambda (_) #t) (lambda (e) (raise-after-cleanups e (list close!)))])
       (set! cn (inproc-netlayer-connect nl (locator-designator loc)))
       (define transport
         (async-transport
          (lambda (frame) (inproc-connection-write-frame! cn frame))
          void
          (resumable-read (lambda () (inproc-connection-begin-read cn)))
          close!))
       (establish-dialed-locator-session
        m loc transport
        #:verified-channel-key #f
        #:pending-dial pending-dial
        #:handshake-timeout-ms handshake-timeout-ms)))))

(define (inproc-netlayer-release! nl)
  (ffi-parent-release! (inproc-netlayer-owner nl)))

(define (inproc-netlayer-listen nl designator)
  (define bs (designator-bytes designator))
  (define lst
    (ffi-parent-open-child
     (inproc-netlayer-owner nl) 'inproc-netlayer-listen
     (lambda (parent-handle)
       (define-values (rc h)
         (glowcap_inproc_listen parent-handle (pin-immobile bs) (bytes-length bs)))
       (check/inproc rc)
       (define-values (fd-rc fd) (glowcap_inproc_listener_readiness_fd h))
       (with-handlers
           ([exn?
             (lambda (e)
               (define cleanup
                 (with-handlers ([exn:fail? values])
                   (check/inproc (glowcap_inproc_listener_release h))
                   #f))
               (raise (if cleanup (retain-cleanup-failure e cleanup) e)))])
         (check/inproc fd-rc))
       (inproc-listener h fd (box 0) (make-semaphore 0) nl))
     inproc-listener-release!))
  (register-transport-finalizer! lst "inproc-listener.finalize" inproc-listener-release!)
  lst)

(define (inproc-netlayer-connect nl designator [codec 'syrup] [max-frame RAW-TRANSPORT-DEFAULT-FRAME-CAP])
  (define bs (designator-bytes designator))
  (define cn
    (ffi-parent-open-child
     (inproc-netlayer-owner nl) 'inproc-netlayer-connect
     (lambda (parent-handle)
       (define-values (rc h)
         (glowcap_inproc_connect parent-handle (pin-immobile bs) (bytes-length bs)
                                 (codec-id codec) max-frame))
       (check/inproc rc)
       (inproc-connection h (make-lane) nl))
     inproc-connection-release!))
  (register-transport-finalizer! cn "inproc-connection.finalize" inproc-connection-release!)
  cn)

(define (inproc-listener-accept lst [codec 'syrup] [max-frame RAW-TRANSPORT-DEFAULT-FRAME-CAP])
  (define nl (inproc-listener-netlayer lst))
  (ffi-parent-accept-child
   (inproc-netlayer-owner nl) 'inproc-listener-accept
   #:accepts (inproc-listener-accepts lst)
   #:closing (inproc-listener-closing lst)
   #:readiness-fd (lambda () (inproc-listener-readiness-fd lst))
   #:accept
   (lambda ()
     (define-values (rc h)
       (glowcap_inproc_accept (inproc-listener-handle lst) (codec-id codec) max-frame))
     (check/inproc rc)
     (inproc-connection h (make-lane) nl))
   #:release inproc-connection-release!
   #:finalizer "inproc-connection.finalize"))

(define (inproc-listener-readiness-fd lst)
  (or (inproc-listener-fd lst) (error 'inproc-listener-readiness-fd "listener is closed")))

;; Closing wakes every parked accepter. An accept is one atomic section, so none
;; is under way when the release runs in another.
(define (inproc-listener-release! lst)
  (when (inproc-listener-handle lst)
    (semaphore-post (inproc-listener-closing lst))
    (define release-code
      (call-as-atomic
       (lambda ()
         (define h (inproc-listener-handle lst))
         (cond
           [h
            (glowcap_inproc_listener_shutdown h)
            (unsafe-file-descriptor->semaphore (inproc-listener-readiness-fd lst) 'remove)
            (set-inproc-listener-handle! lst #f)
            (set-inproc-listener-fd! lst #f)
            (glowcap_inproc_listener_release h)]
           [else OK]))))
    (inproc-netlayer-forget! (inproc-listener-netlayer lst) lst)
    (check/inproc release-code)))

;; Park the calling thread for one whole frame's bytes, or `eof` on a graceful
;; end of stream. Other threads in the place keep running, unless Racket was built
;; without OS threads.
(define (inproc-connection-read-frame cn)
  (call-with-values (lambda () (inproc-connection-begin-read cn)) await-call))

;; Start that read and answer `(values done take)`: `done` is ready once the
;; frame or the end of stream arrived, and `take` then answers it.
(define (inproc-connection-begin-read cn)
  (glowcap_inproc_conn_begin_read_frame
   (inproc-connection-read-lane cn)
   (live-handle 'inproc-connection-read-frame cn)
   glowcap_managed_frame_release
   (lambda (code diagnostic) (check-with code (lambda () diagnostic)))))

;; Answers the FFI handle, or raises once it is released.
(define ((live-handle who cn))
  (or (inproc-connection-handle cn) (error who "connection is closed")))

;; The write never waits, so one atomic section holds the handle check and the
;; call, and no release lands between them.
(define (inproc-connection-write-frame! cn frame)
  (define buf (pin-immobile frame))
  (define live (live-handle 'inproc-connection-write-frame! cn))
  (define rc
    (call-as-atomic
     (lambda ()
       (glowcap_inproc_conn_write_frame
        (live) (make-GlowcapFrame buf (bytes-length frame) FRAME-SHAPE-BYTE)))))
  ;; The frame cstruct is retained as the call's argument, but it carries only
  ;; `buf`'s raw address. The sink keeps the pinned payload live for the write.
  (void/reference-sink buf)
  (check/inproc rc))

;; Shutdown ends a read in progress. The handle is freed once the read lane is
;; idle, so no C call still uses it. Shutdown reads the handle and uses it in
;; one atomic section, so a second releaser cannot free it in between.
(define (inproc-connection-release! cn)
  (refuse-wait-in-turn 'inproc-connection-release!)
  (when (inproc-connection-handle cn)
    (call-as-atomic
     (lambda ()
       (define h (inproc-connection-handle cn))
       (when h (glowcap_inproc_conn_shutdown h))))
    (call-when-idle
     (list (inproc-connection-read-lane cn))
     (lambda ()
       (when (inproc-connection-handle cn)
         (glowcap_inproc_conn_release (inproc-connection-handle cn))
         (set-inproc-connection-handle! cn #f))))
    (inproc-netlayer-forget! (inproc-connection-netlayer cn) cn)))
