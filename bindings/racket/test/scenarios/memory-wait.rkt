#lang racket/base
;; A session the Host ends because a call stayed refused for memory for as long as the
;; Host's memory patience. Neither the retry nor the original patience can satisfy
;; the two-second bound after patience changes.

(require "../../glowcap.rkt"
         "../../private/host.rkt"
         "../../private/errors.rkt"
         "support.rkt")

(define current-memory-retry-ms (test-hook "action.rkt" 'current-memory-retry-ms))
(define retry-ms 60000)
(define patience-ms 60)

(define r (open-rig (lambda (exporter) (host-publish exporter "echo" (lambda (_method n) n)))))
(define server (rig-exporter r))
(define-values (serving served)
  (parameterize ([current-memory-retry-ms retry-ms]) (serve-accepted r)))
(sync-idle!)

;; The least limit the Host accepts leaves no room for a new call.
(let search ([low (host-memory-allocated server)]
             [high (+ (host-memory-allocated server) (expt 2 30))])
  (cond
    [(< low high)
     (define middle (quotient (+ low high) 2))
     (if (with-handlers ([exn:fail:glowcap? (lambda (_) #f)])
           (host-set-memory-limit! server middle)
           #t)
         (search low middle)
         (search (add1 middle) high))]
    [else (host-set-memory-limit! server low)]))
(host-set-memory-patience! server 60000)

(define began (current-inexact-monotonic-milliseconds))
(define asking
  (thread (lambda () (with-handlers ([exn? void]) (session-fetch (rig-dialed r) "echo")))))
(sync-idle!)
(let-values ([(refusing held _refused _ended) (host-memory-standing server)])
  (expect (and refusing (= held 1)) "the wait is underway before shortening patience"))
(host-set-memory-patience! server patience-ms)
(expect (sync/timeout 2 serving) "a session whose call stays refused is ended")
(define waited (- (current-inexact-monotonic-milliseconds) began))
(define ended (unbox served))
;; The Host is given whole milliseconds, rounded down.
(expect (>= waited (sub1 patience-ms))
        (format "the session ended ~a ms into a ~a ms wait" waited patience-ms))
(expect (and (exn:fail:glowcap? ended)
             (exn:fail:glowcap-abort ended)
             (regexp-match? #rx"OutOfMemory"
                            (abort-info-error-name (exn:fail:glowcap-abort ended))))
        (format "the session ends for memory: ~s" ended))
(let ([whole (machine-memory-share 100)])
  (expect (and (positive? whole) (<= (- whole (* 2 (machine-memory-share 50))) 1))
          "a share of the machine's memory is half of the whole"))
(let-values ([(refusing _held _refused ended-count) (host-memory-standing server)])
  (expect (and refusing (= 1 ended-count)) "the Host's standing counts the session it ended"))
(expect (sync/timeout 5 asking) "the call of an ended session settles")
(host-set-memory-limit! server #f)
(close-rig! r)
(printf "racket test OK: a session whose call stays refused for memory is ended\n")
