#lang racket/base
;; Internal: the raw `ffi/unsafe` loader for libglowcap_net_transport_tcp.
;;
;; Nothing here is public; `../glowcap-tcp.rkt` is the ergonomic surface over it.
;; This loader opens ONLY the TCP transport archive, which carries the
;; `glowcap_tcp_*` family plus its own thread-local last-error. The `_fun`
;; signatures name the shared frame cstructs from `ffi-shared.rkt`, which the
;; TCP and core archives agree on by layout; reading a frame back through `glowcap_managed_frame_release` is a core
;; call, so the public module reaches that through the core seam, not here.
;;
;; The bound functions and their out-cell wrappers are generated from the
;; archive's annotated symbol inventory (`ffi-tcp-gen.rkt`, `zig build
;; gen-binding-racket-ffi`); this module owns the prose and re-provides them.
;; A connect parks the place's own thread on the socket, and the generated
;; `#:blocking?` mark only keeps the collector cooperative during that park.
;; Netlayer shutdown cancels a connect owned by a different FFI thread before
;; parent release joins it.
(require "constants.rkt"
         ffi/unsafe
         "ffi-shared.rkt"
         "ffi-tcp-gen.rkt"
         "off-place.rkt")
(provide (except-out (all-from-out "ffi-tcp-gen.rkt")
                     glowcap_tcp_connect*
                     glowcap_tcp_accept*
                     glowcap_tcp_accept_ready*
                     glowcap_tcp_conn_read_frame*
                     glowcap_tcp_conn_write_frame*
                     glowcap_tcp_conn_release*)
         glowcap_tcp_connect
         glowcap_tcp_accept_ready
         glowcap_tcp_conn_begin_read_frame
         glowcap_tcp_conn_write_frame
         glowcap_tcp_conn_release)

(define (glowcap_tcp_connect netlayer host host-len port options codec max-frame)
  (call/out _pointer #f
            (lambda (out)
              (call/without-diagnostic glowcap_tcp_connect*
                                       netlayer host host-len port options codec
                                       max-frame out))))

;; The place's own thread makes this call, so it takes only a queued connection
;; and answers WOULD-BLOCK otherwise.
(define (glowcap_tcp_accept_ready listener options codec max-frame)
  (call/out _pointer #f
            (lambda (out)
              (call/without-diagnostic glowcap_tcp_accept_ready*
                                       listener options codec max-frame out))))

;; Both frame calls wait on the partner, so each runs off the place on its own
;; lane. A read starts as `begin-read-frame/off-place` describes.
(define (glowcap_tcp_conn_begin_read_frame lane live-conn release-frame refuse)
  (begin-read-frame/off-place lane live-conn glowcap_tcp_conn_read_frame* release-frame refuse))

;; Write the bytes of `frame` and return `(values rc diagnostic)`. The frame
;; cstruct carries only the payload's raw address, so the call borrows the payload
;; by name.
(define (glowcap_tcp_conn_write_frame lane live-conn frame)
  (define payload (pin-immobile frame))
  (define-values (rc diagnostic _result)
    (call/off-place lane live-conn glowcap_tcp_conn_write_frame*
                    (make-GlowcapFrame payload (bytes-length frame) FRAME-SHAPE-BYTE)
                    #:borrowed payload))
  (values rc diagnostic))

(define (glowcap_tcp_conn_release conn)
  (release-result-code (call/without-diagnostic glowcap_tcp_conn_release* conn)))
