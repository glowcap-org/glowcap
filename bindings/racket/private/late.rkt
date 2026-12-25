#lang racket/base
;; The bindings of modules that require each other, so neither can name the other
;; in an ordinary `require`.
;;
;; `late-require` names them, and the first use finds them. Finding one may load a
;; module or wait for a thread that is loading one, which must not happen in
;; atomic mode. `resolve-late-bindings!` therefore finds all of them, and a Host
;; and a driver loop call it before they are made. `#:when-loaded` marks a module
;; that opens a library its caller may not have. It is found there only once
;; something else has loaded it.

(require (for-syntax racket/base)
         ffi/unsafe/atomic
         racket/runtime-path)

(provide late-require resolve-late-bindings!)

;; `value` is a box, so a binding whose value is #f is still found once.
(struct link (module-path namespace name when-loaded? [value #:mutable]))

(define unresolved '())

(define (make-link module-path namespace name when-loaded?)
  (define made (link module-path namespace name when-loaded? #f))
  (call-as-atomic (lambda () (set! unresolved (cons made unresolved))))
  made)

(define (resolve! l)
  (parameterize ([current-namespace (link-namespace l)])
    (set-link-value!
     l
     (box (namespace-call-with-registry-lock
           (current-namespace)
           ;; Only this resolve loads a module that nothing has loaded yet.
           (lambda ()
             (dynamic-require (module-path-index-resolve (link-module-path l) #t)
                              (link-name l)))))))
  (call-as-atomic (lambda () (set! unresolved (remq l unresolved)))))

(define (link-ref l)
  (unless (link-value l) (resolve! l))
  (unbox (link-value l)))

(define (ready? l)
  (or (not (link-when-loaded? l))
      (parameterize ([current-namespace (link-namespace l)])
        (module-declared? (link-module-path l) #f))))

;; Loading a module can name more bindings, so look again until none is ready.
(define (resolve-late-bindings!)
  (define found (filter ready? unresolved))
  (unless (null? found)
    (for-each resolve! found)
    (resolve-late-bindings!)))

(define-syntax (late-require stx)
  (syntax-case stx ()
    [(_ clause ...)
     #'(begin (late-require-clause clause) ...)]))

(define-syntax (late-require-clause stx)
  (syntax-case stx ()
    [(_ [#:when-loaded module-path (name ...)]) #'(late-links module-path #t (name ...))]
    [(_ [module-path (name ...)]) #'(late-links module-path #f (name ...))]))

(define-syntax (late-links stx)
  (syntax-case stx ()
    [(_ module-path when-loaded? (name ...))
     (with-syntax ([(the-link ...) (generate-temporaries #'(name ...))]
                   [(found ...) (generate-temporaries #'(name ...))])
       #'(begin
           (define-runtime-module-path-index the-path 'module-path)
           (define the-link
             (make-link the-path
                        (variable-reference->namespace (#%variable-reference))
                        'name when-loaded?))
           ...
           (define-syntax (found use)
             (syntax-case use ()
               [(_ arg (... ...)) #'((link-ref the-link) arg (... ...))]
               [_ (identifier? use) #'(link-ref the-link)]))
           ...
           ;; `all-defined-out` in the requiring module leaves these out.
           (define-syntax name
             (make-rename-transformer
              (syntax-property (quote-syntax found) 'not-provide-all-defined #t)))
           ...))]))
