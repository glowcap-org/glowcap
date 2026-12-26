#lang racket/base
;; Internal: the notes the archive resolver in lib-resolve.rkt leaves behind.

(require ffi/unsafe/atomic)

(provide note!
         open-notes
         install-resolution-note-sink!
         pending-resolution-notes)

;; The resolver prints only the notice that it is downloading. A soft failure
;; or the bare-name fallback becomes a resolution note: an archive that then
;; fails to load names the notes in its error, and once the package has loaded,
;; `take-runtime-failures!` returns them as `library-resolution` events. Notes
;; wait here, capped, until the failure journal installs its sink. The sections
;; below are atomic, so a thread killed in one holds nothing.
(define note-cap 16)
(define pending-notes '()) ; newest first
(define note-sink #f)
;; Each open also keeps the notes its own resolution makes, so a load that
;; then fails names them whether or not the journal's sink took them.
(define notes-per-open 8)
(define open-notes (make-parameter #f)) ; a box of newest-first notes, or #f

(define (note! msg)
  (define collecting (open-notes))
  (when (and collecting (< (length (unbox collecting)) notes-per-open))
    (set-box! collecting (cons msg (unbox collecting))))
  (define sink
    (call-as-atomic
     (lambda ()
       (or note-sink
           (begin
             (when (< (length pending-notes) note-cap)
               (set! pending-notes (cons msg pending-notes)))
             #f)))))
  (when sink (sink msg)))

(define (install-resolution-note-sink! sink)
  (define backlog
    (call-as-atomic
     (lambda ()
       (begin0 (reverse pending-notes)
               (set! pending-notes '())
               (set! note-sink sink)))))
  (for-each sink backlog))

(define (pending-resolution-notes)
  (reverse pending-notes))
