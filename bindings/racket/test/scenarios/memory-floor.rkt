#lang racket/base
;; A floor set while a call waits lets the Host read that call, with the limit still
;; refusing new work.

(require "../../glowcap.rkt"
         "../../private/host.rkt"
         "../../private/errors.rkt"
         "support.rkt")

(define current-memory-retry-ms (test-hook "action.rkt" 'current-memory-retry-ms))

(define r (open-rig (lambda (exporter) (host-publish exporter "echo" (lambda (_method n) n)))))
(define server (rig-exporter r))
(define-values (serving served)
  (parameterize ([current-memory-retry-ms 5]) (serve-accepted r)))
(sync-idle!)

;; The least limit is all room for work that frees memory. A limit larger by what the
;; server holds refuses new work from exactly that much, and has room under it for one
;; call.
(define held (host-memory-allocated server))
(define least
  (let search ([low held] [high (+ held (expt 2 30))])
    (cond
      [(< low high)
       (define middle (quotient (+ low high) 2))
       (if (with-handlers ([exn:fail:glowcap? (lambda (_) #f)])
             (host-set-memory-limit! server middle)
             #t)
           (search low middle)
           (search (add1 middle) high))]
      [else low])))
(host-set-memory-limit! server (+ least held -1))

(define answer (box #f))
(define asking
  (thread (lambda ()
            (with-handlers ([exn? (lambda (e) (set-box! answer e))])
              (session-fetch (rig-dialed r) "echo")
              (set-box! answer 'served)))))
(expect (not (sync/timeout 0.2 asking)) "a Host that refuses new work holds a call")
(host-set-memory-session-floor! server #xffffffff)
(expect (sync/timeout 3 asking) "a call from a session under its floor is read")
(expect (eq? (unbox answer) 'served) (format "the call is served: ~s" (unbox answer)))
(expect (not (sync/timeout 0 serving)) "a session under its floor stays open")
(host-set-memory-limit! server #f)
(close-rig! r)
(printf "racket test OK: a floor set while a call waits lets the Host read it\n")
