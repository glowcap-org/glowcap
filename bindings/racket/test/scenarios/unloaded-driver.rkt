#lang racket/base
;; A program that requires only the public modules opens a Runtime. Nothing has loaded the
;; driver loop there, so `open-runtime` loads it. The other scenarios load it themselves,
;; so this one looks from a namespace of its own.

(require racket/runtime-path
         "support.rkt")

(define-runtime-path glowcap-module "../../glowcap.rkt")
(define-runtime-path registry-module "../../private/transport.rkt")

(let ()
  (define installed (exn:fail "installed" (current-continuation-marks)))
  (parameterize ([current-namespace (make-base-empty-namespace)])
    (define open-runtime (dynamic-require glowcap-module 'open-runtime))
    (define make-driver-provider (dynamic-require registry-module 'make-driver-provider))
    (failing installed
      (open-runtime #:providers
                    (list (make-driver-provider (lambda (_lp _host) (raise installed))))))))
(printf "racket test OK: a program with only the public modules opens a driver loop\n")
