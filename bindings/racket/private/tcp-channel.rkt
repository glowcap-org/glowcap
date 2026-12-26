#lang racket/base
;; Racket-runtime TCP realization for a byte-fed Host. FFI provider
;; construction and this connector are separate pieces of the TCP package.

(require racket/tcp
         "async.rkt"
         (only-in "turn.rkt" call-waiting))

(provide open-tcp-byte-transport)

(define (open-tcp-byte-transport host port)
  (define connection (make-custodian))
  (with-handlers ([(lambda (_) #t)
                   (lambda (error)
                     (custodian-shutdown-all connection)
                     (raise error))])
    (define-values (in out)
      (parameterize ([current-custodian connection])
        (call-waiting 'connect (lambda () (tcp-connect host port)))))
    (port-transport in out #:custodian connection)))
