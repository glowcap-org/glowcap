#lang racket/base
;; Internal: the raw `ffi/unsafe` loader for libglowcap_net_transport_inproc.
;;
;; Nothing here is public; `../glowcap-inproc.rkt` is the ergonomic surface over
;; it. This loader opens ONLY the in-process transport archive, which carries
;; the `glowcap_inproc_*` family plus its own thread-local last-error. The
;; in-process netlayer is socket-free: two peers in one process wired by pipes,
;; so accept and the frame reads wait on the partner. The public module enters
;; accept only once its listener is readable, and a read runs off the place where
;; Racket has OS threads.
;;
;; The bound functions and their out-cell wrappers are generated from the
;; archive's annotated symbol inventory (`ffi-inproc-gen.rkt`, `zig build
;; gen-binding-racket-ffi`); this module owns the prose and re-provides them.
(require "constants.rkt"
         ffi/unsafe
         "ffi-shared.rkt"
         "off-place.rkt"
         "ffi-inproc-gen.rkt")
(provide (except-out (all-from-out "ffi-inproc-gen.rkt")
                     glowcap_inproc_connect*
                     glowcap_inproc_accept*
                     glowcap_inproc_conn_read_frame*
                     glowcap_inproc_conn_write_frame*
                     glowcap_inproc_listener_release*)
         glowcap_inproc_connect
         glowcap_inproc_accept
         glowcap_inproc_conn_begin_read_frame
         glowcap_inproc_conn_write_frame
         glowcap_inproc_listener_release)

(define (glowcap_inproc_connect netlayer designator designator-len codec max-frame)
  (call/out _pointer #f
            (lambda (out)
              (call/without-diagnostic glowcap_inproc_connect*
                                       netlayer designator designator-len codec
                                       max-frame out))))

(define (glowcap_inproc_accept listener codec max-frame)
  (call/out _pointer #f
            (lambda (out)
              (call/without-diagnostic glowcap_inproc_accept*
                                       listener codec max-frame out))))

;; A read waits on the partner, so it runs off the place on the connection's read
;; lane, as `begin-read-frame/off-place` describes. A write appends to an
;; unbounded pipe and never waits.
(define (glowcap_inproc_conn_begin_read_frame lane live-conn release-frame refuse)
  (begin-read-frame/off-place lane live-conn glowcap_inproc_conn_read_frame* release-frame refuse))

(define (glowcap_inproc_conn_write_frame conn frame)
  (call/without-diagnostic glowcap_inproc_conn_write_frame* conn frame))

(define (glowcap_inproc_listener_release listener)
  (release-result-code (call/without-diagnostic glowcap_inproc_listener_release* listener)))
