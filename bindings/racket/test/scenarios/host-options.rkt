#lang racket/base
;; One family of the Racket binding's test suite, loadable on its own: how a
;; Host is built and what open-runtime accepts beside an adopted one.

(require "../../glowcap.rkt"
         "../../glowcap-tcp.rkt"
         "../../private/locator.rkt"
         (combine-in "../../private/host.rkt" "../../private/host/state.rkt")
         "../../private/errors.rkt"
         "../../private/constants.rkt"
         "support.rkt")

(for ([invalid-seed (list (make-bytes 31) (make-bytes 33))])
  (define refused
    (with-handlers ([exn:fail:glowcap? values])
      (make-host invalid-seed)
      #f))
  (expect (and (exn:fail:glowcap? refused)
               (= ERR-INVALID-ARGUMENT (exn:fail:glowcap-code refused)))
          "Host must reject a seed that is not 32 bytes"))

;; A memory limit is kept, read back, and removed. One with no room for a
;; frame is refused and changes nothing.
(define limited-host (make-host (make-bytes 32 9)))
(define held-before (host-memory-allocated limited-host))
(host-publish limited-host "counted" (lambda (method . args) (void)))
(expect (and (not (host-memory-limit limited-host))
             (> (host-memory-allocated limited-host) held-before))
        "a new Host counts its memory under no limit")
(for ([unkept (list 0 -1 1 (expt 2 64))])
  (define refused
    (with-handlers ([exn:fail:glowcap? values])
      (host-set-memory-limit! limited-host unkept)
      #f))
  (expect (and (exn:fail:glowcap? refused)
               (= ERR-INVALID-ARGUMENT (exn:fail:glowcap-code refused))
               (not (host-memory-limit limited-host)))
          "a memory limit the Host cannot keep is refused and changes nothing"))
(define least-limit (host-least-memory-limit limited-host))
(host-set-memory-limit! limited-host least-limit)
(expect (equal? least-limit (host-memory-limit limited-host))
        "the least limit the Host reports is taken")
(host-set-memory-limit! limited-host (* 64 1024 1024))
(expect (equal? (* 64 1024 1024) (host-memory-limit limited-host))
        "a Host keeps the memory limit it is given")
(host-set-memory-limit! limited-host #f)
(expect (not (host-memory-limit limited-host)) "#f removes the memory limit")
(host-set-memory-patience! limited-host 250)
(host-set-memory-session-floor! limited-host (* 16 1024))
(for ([unkept (list -1 1.5 (expt 2 32))])
  (define refused
    (with-handlers ([exn:fail:glowcap? values])
      (host-set-memory-session-floor! limited-host unkept)
      #f))
  (expect (and (exn:fail:glowcap? refused)
               (= ERR-INVALID-ARGUMENT (exn:fail:glowcap-code refused)))
          "a session floor the Host cannot keep is refused"))
(for ([unkept (list -1 0 1.5 (expt 2 32))])
  (define refused
    (with-handlers ([exn:fail:glowcap? values])
      (host-set-memory-patience! limited-host unkept)
      #f))
  (expect (and (exn:fail:glowcap? refused)
               (= ERR-INVALID-ARGUMENT (exn:fail:glowcap-code refused)))
          "a wait the Host cannot keep is refused"))
(host-close! limited-host)

(define caller-seed (make-bytes 32 7))
(define owned-seed-host (make-host caller-seed))
(bytes-set! caller-seed 0 8)
(expect (immutable? (host-seed owned-seed-host))
        "Host must expose an immutable seed")
(expect (= 7 (bytes-ref (host-seed owned-seed-host) 0))
        "Host must retain an owned seed copy")
(host-close! owned-seed-host)

(define locator-host (make-fresh-host))
(host-set-advertised-locator!
 locator-host
 (locator "tcp" "127.0.0.1:7441" (hash) 'map))
(host-remove-advertised-locator! locator-host "tcp")
(host-close! locator-host)

(define profile-host (make-fresh-host))
(define profile-conflict
  (with-handlers ([exn:fail:glowcap? values])
    (open-test-session (tcp-locator "127.0.0.1" 1)
             #:adopt-host profile-host
             #:captp-version 'next)
    #f))
(expect (and (exn:fail:glowcap? profile-conflict)
             (= ERR-INVALID-ARGUMENT (exn:fail:glowcap-code profile-conflict)))
        "connect: an adopted Host refuses a Host option")
(host-close! profile-host)

;; An adopted Host keeps its own profile, so open-runtime refuses every Host
;; option beside it, even one that would match.
(define adopt-options-host (make-fresh-host))
(define adopt-options-refusal
  (with-handlers ([exn:fail:glowcap? values])
    (open-test-session (tcp-locator "127.0.0.1" 1)
                       #:adopt-host adopt-options-host
                       #:codec (host-codec adopt-options-host))
    #f))
(expect (and (exn:fail:glowcap? adopt-options-refusal)
             (= ERR-INVALID-ARGUMENT (exn:fail:glowcap-code adopt-options-refusal))
             (regexp-match? #rx"#:adopt-host cannot be combined with Host options \\(#:codec\\)"
                            (exn-message adopt-options-refusal)))
        "open-runtime: an adopted Host refuses a matching #:codec by name")
(host-close! adopt-options-host)

;; A minted Host takes #:local-turn-budget through the same open-runtime call.
(define budget-runtime
  (open-runtime #:providers (list (tcp-provider (make-tcp-config #:profiles (list TCP-PROFILE-TCP)))) #:local-turn-budget 8))
(expect (host? (runtime-host budget-runtime))
        "open-runtime: #:local-turn-budget opens a minted Host")
(runtime-close! budget-runtime)
(for ([budget (list -1 1.5 (expt 2 32) "8")])
  (expect (with-handlers ([exn:fail:glowcap?
                           (lambda (e) (= ERR-INVALID-ARGUMENT (exn:fail:glowcap-code e)))])
            (make-host (make-bytes 32 7) #:local-turn-budget budget)
            #f)
          "make-host: a #:local-turn-budget outside the C range is refused by name"))
;; A handshake timeout is checked before open-runtime makes anything.
(for ([timeout (list -1 1.5 (expt 2 31) "8")])
  (expect (with-handlers ([exn:fail:glowcap?
                           (lambda (e) (= ERR-INVALID-ARGUMENT (exn:fail:glowcap-code e)))])
            (open-runtime #:providers (list (tcp-provider (make-tcp-config #:profiles (list TCP-PROFILE-TCP))))
                          #:handshake-timeout-ms timeout)
            #f)
          "open-runtime: a #:handshake-timeout-ms outside the driver's range is refused by name"))
(for ([timeout (list #f 0)])
  (define unlimited
    (open-runtime #:providers (list (tcp-provider (make-tcp-config #:profiles (list TCP-PROFILE-TCP))))
                  #:handshake-timeout-ms timeout))
  (runtime-close! unlimited))
(printf "racket test OK: Host construction and open-runtime refuse what they must\n")

(let* ([obs (make-observer)] [ticket (observer-begin! obs 7)])
  (for ([n (list -1 (expt 2 64))])
    (expect (with-handlers ([(saying #rx"contract violation") (lambda (_) #t)])
              (observer-begin! obs n)
              #f)
            "invalid observation time must leave the ticket intact"))
  (expect (eq? (observer-finish! obs ticket #:available #t #:changed #f #:resync #f) 'current)
          "confirmed observer ticket")
  (expect (eq? (observer-state obs 12 5) 'stale) "expired observer")
  (define late (observer-begin! obs 13))
  (observer-invalidate! obs)
  (expect (eq? (observer-finish! obs late #:available #t #:changed #f #:resync #f) 'stale)
          "invalidated observer ticket")
  (observer-close! obs)
  (expect (not (observer-begin! obs 14)) "closed observer"))
