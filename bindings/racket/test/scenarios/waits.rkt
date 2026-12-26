#lang racket/base
;; Every wait in the binding goes through `private/turn.rkt`, which refuses it
;; inside a behavior. A module that waited some other way could stop every Racket
;; thread for good, so this check reads the source and names each one that does.

(require racket/list
         racket/sequence
         racket/path
         racket/runtime-path
         racket/string
         "support.rkt")

(define-runtime-path binding-root "../..")

;; What waits for another thread, a partner, another process, or time.
(define WAITS
  '(sync sync/enable-break sync/timeout sync/timeout/enable-break
    semaphore-wait semaphore-wait/enable-break
    call-with-semaphore call-with-semaphore/enable-break
    thread-wait thread-receive sleep force lazy-require call-in-nested-thread
    channel-get channel-put async-channel-get async-channel-put
    place-channel-get place-channel-put/get place-wait
    tcp-connect tcp-connect/enable-break tcp-accept tcp-accept/enable-break
    write-bytes flush-output close-output-port
    read-bytes read-line read-string port->bytes port->string
    system system* process process* subprocess open-glowcap-archive))

;; Each module that waits for itself, what it calls, and why no behavior can be
;; stopped there.
(define ALLOWED
  '(("private/turn.rkt" (sync/timeout sync/timeout/enable-break)
     "This is the one place that waits.")
    ("private/lib-resolve.rkt"
     (system* subprocess port->string close-output-port sleep open-glowcap-archive)
     "It loads the libraries the refusal itself needs. A library loaded later is loaded inside call-waiting.")
    ("private/webrtc/runtime-test.rkt" (sleep sync/timeout call-with-semaphore)
     "It is test support.")
    ("relay.rkt"
     (tcp-connect write-bytes flush-output close-output-port call-with-semaphore
      sleep semaphore-wait sync/timeout thread-wait async-channel-get sync)
     "It is a program of its own and hosts no behavior.")
    ("private/loop/listeners.rkt" (glowcap_driver_listen)
     "The call only begins a listener, and an event reports its setup.")
    ("private/webrtc/netlayer.rkt"
     (netlayer-provide-answer netlayer-provide-candidate netlayer-fail-exchange)
     "The calls wait for the WebRTC library alone, never for a partner or a Racket thread.")
    ("glowcap-inproc.rkt" (glowcap_inproc_accept glowcap_inproc_conn_write_frame)
     "The accept runs once a connection is queued, and the write queues its frame.")
    ("glowcap-onion.rkt" (glowcap_onion_conn_write_frame)
     "The declaration runs the call on an OS thread and parks until it returns.")
    ("glowcap-tcp.rkt" (glowcap_tcp_conn_write_frame)
     "The declaration runs the call on an OS thread and parks until it returns.")))

(define (last-name path) (path->string (file-name-from-path path)))

(define (racket-modules paths)
  (filter (lambda (path) (regexp-match? #rx"[.]rkt$" (path->string path))) paths))

(define private-modules
  (racket-modules
   (sequence->list
    (in-directory (build-path binding-root "private")
                  (lambda (dir) (not (equal? (last-name dir) "compiled")))))))
(define public-modules (racket-modules (directory-list binding-root #:build? #t)))

(define (module-datum path)
  (call-with-input-file path
    (lambda (in)
      (parameterize ([read-accept-reader #t] [read-accept-lang #t])
        (syntax->datum (read-syntax path in))))))

;; The generated modules declare the C calls and mark the ones that may block. The
;; `ffi-` modules beside them only wrap those, so a call counts where it is used.
(define (generated? path) (regexp-match? #rx"^ffi-.*-gen[.]rkt$" (last-name path)))
(define (wrapper? path) (regexp-match? #rx"^ffi-" (last-name path)))

;; The C calls a generated module marks as blocking, spelled as a caller spells
;; them: the C name, or the key of an archive's table. A release or a close is
;; left out, because it ends work and waits for no partner.
(define (blocking-calls datum)
  (define (blocking? form)
    (and (pair? form) (eq? (car form) '_fun) (memq '#:blocking? form) #t))
  (define (c-name form)
    (define given (memq '#:c-id form))
    (define name (if given (cadr given) (cadr form)))
    (symbol->string (if (pair? name) (cadr name) name)))
  (define (as-called name)
    (define keyed (regexp-match #rx"^glowcap_(?:iroh|webrtc)_(.*)$" name))
    (string->symbol (if keyed (string-replace (cadr keyed) "_" "-") name)))
  (let walk ([form datum])
    (cond
      [(not (list? form)) '()]
      [(ormap blocking? form)
       (define name (c-name form))
       (if (regexp-match? #rx"_(release|close)$" name) '() (list (as-called name)))]
      [else (append-map walk form)])))

;; The members of `names` that `datum` uses outside `call-waiting`. A zero timeout
;; only looks, and a test submodule runs in no program. A quoted symbol counts only
;; as the key of an archive's table.
(define (raw-waits datum names)
  (remove-duplicates
   (let walk ([form datum])
     (cond
       [(symbol? form) (if (memq form names) (list form) '())]
       [(not (pair? form)) '()]
       [(memq (car form) '(require provide call-waiting)) '()]
       [(eq? (car form) 'quote) (remove* WAITS (walk (cdr form)))]
       [(and (memq (car form) '(module module+ module*))
             (pair? (cdr form))
             (eq? (cadr form) 'test))
        '()]
       [(and (eq? (car form) 'sync/timeout) (pair? (cdr form)) (eqv? (cadr form) 0))
        (walk (cddr form))]
       [else (append (walk (car form)) (walk (cdr form)))]))))

(define blocking (append-map blocking-calls (map module-datum (filter generated? private-modules))))

;; The guard finds a wait however it is reached, and only a wait.
(for ([plant (in-list
              '(((define (f e) (sync e)) (sync))
                ((define wait (if breakable? sync/enable-break sync)) (sync/enable-break sync))
                ((define (f t) (apply map thread-wait t)) (thread-wait))
                ((define (f h) (check (glowcap_tcp_conn_read_frame h))) (glowcap_tcp_conn_read_frame))
                ((define (f) ((iroh-fn 'netlayer-new) #f)) (netlayer-new))
                ((define (f e) (sync/timeout 0.5 e)) (sync/timeout))
                ((define (f e) (sync/timeout 0 e)) ())
                ((define (f e) (sync/timeout 0 (begin (sleep 1) e))) (sleep))
                ((define (f h) (call-waiting 'f (lambda () (glowcap_tcp_connect h)))) ())
                ((define (f e) (park 'f e)) ())
                ((define scopes '(process host)) ())
                ((module+ test (sync never-evt)) ())))])
  (define found (raw-waits (car plant) (append WAITS blocking)))
  (expect (equal? found (cadr plant))
          (format "the wait check found ~s in ~s" found (car plant))))

(define used
  (for*/list ([path (in-list (append private-modules public-modules))]
              #:unless (generated? path)
              [wait (in-list (raw-waits (module-datum path)
                                        (if (wrapper? path) WAITS (append WAITS blocking))))])
    (cons (path->string (find-relative-path (simplify-path binding-root) (simplify-path path)))
          wait)))
(define allowed
  (for*/list ([row (in-list ALLOWED)] [wait (in-list (cadr row))]) (cons (car row) wait)))
(define raw (remove* allowed used))
(expect (null? raw) (format "waits outside park and call-waiting: ~s" raw))
(define stale (remove* used allowed))
(expect (null? stale) (format "allowed waits that nothing makes: ~s" stale))
(printf "racket test OK: every wait goes through the one that refuses inside a behavior\n")
