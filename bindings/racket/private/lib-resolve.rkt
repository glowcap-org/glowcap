#lang racket/base
;; Internal: publishable C-ABI archive resolve + open (ADR-0023).
;;
;; Language-native cascade: GLOWCAP_LIB_DIR → abi-versioned cache → zig-out →
;; bare name (refused on Windows and macOS). Mirror of
;; bindings/python/glowcap/_lib_resolve.py. The shared cstruct vocabulary stays
;; in ffi-shared.rkt. This module owns path resolution and ffi-lib only.
(require ffi/unsafe
         json
         racket/file
         racket/list
         racket/path
         racket/port
         racket/runtime-path
         racket/string
         racket/system)
(provide open-glowcap-archive
         require-archive-fingerprint!
         install-resolution-note-sink!)

;; Resolution notes, the record of a soft failure or a bare-name fallback.
(require "resolution-notes.rkt")

(define (require-archive-fingerprint! who read expected)
  (define actual (read))
  (unless (= actual expected)
    (error who
           "callable surface does not match this binding (expected ~x, got ~x); rebuild the FFI libraries"
           expected actual)))

(module+ test
  (require rackunit)
  (check-not-exn
   (lambda () (require-archive-fingerprint! 'test (lambda () #x1234) #x1234)))
  (check-exn
   #rx"callable surface does not match.*rebuild the FFI libraries"
   (lambda () (require-archive-fingerprint! 'test (lambda () #x5678) #x1234)))
  ;; A soft failure is retained, never printed, and reaches the sink once
  ;; one is installed.
  (define printed (open-output-string))
  (define seen '())
  (parameterize ([current-error-port printed])
    (putenv "GLOWCAP_STRICT" "")
    (soft-fail! "first")
    (check-equal? (pending-resolution-notes) '("first (soft-fail)"))
    (install-resolution-note-sink! (lambda (note) (set! seen (cons note seen))))
    (soft-fail! "second"))
  (check-equal? (get-output-string printed) "")
  (check-equal? (reverse seen) '("first (soft-fail)" "second (soft-fail)"))
  (check-equal? (pending-resolution-notes) '())
  (for ([value '(#"cache" #"/cache" #"\\cache" #"C:" #"C:cache" #"\\\\server")])
    (check-false (complete-cache-path? (bytes->path value 'windows))))
  (for ([value '(#"C:\\cache" #"C:/cache" #"\\\\server\\share\\cache")])
    (check-true (complete-cache-path? (bytes->path value 'windows))))
  ;; The cases every binding's resolver answers alike.
  (define checkout (simplify-path (build-path package-private-dir 'up 'up 'up) #f))
  (check-equal? (path->directory-path (find-dev-root)) checkout)
  (define shared-cases
    (call-with-input-file (build-path checkout "tools" "c-abi" "c-abi-resolve-cases.json") read-json))
  (define siblings
    (for/list ([(binding copy) (in-hash (hash-ref (load-contract) 'package_copies))]
               #:unless (eq? binding 'racket))
      (path->string (path-only copy))))
  (for ([case (in-list (hash-ref shared-cases 'checkout_cases))])
    (define location (string-replace (hash-ref case 'package) "{position}" "bindings/racket/private"))
    (for ([sibling (in-list (if (string-contains? location "{sibling}") siblings '("")))])
      (define found (find-dev-root (build-path checkout (string-replace location "{sibling}" sibling))))
      (check-equal? (and found (path->directory-path found))
                    (and (hash-ref case 'checkout) checkout)
                    (format "~a ~a" (hash-ref case 'id) sibling))))
  (for ([case (in-list (hash-ref shared-cases 'bare_name_cases))])
    (check-equal? (bare-name-refused? (hash-ref case 'os)) (hash-ref case 'refused) (hash-ref case 'os)))
  (define temporary (make-temporary-file "glowcap-cache~a" 'directory))
  (dynamic-wind
   void
   (lambda ()
     (parameterize ([current-environment-variables (environment-variables-copy (current-environment-variables))])
       (for ([name '(#"GLOWCAP_CACHE_DIR" #"HOME" #"USERPROFILE" #"XDG_CACHE_HOME")])
         (environment-variables-set! (current-environment-variables) name #f))
       (putenv "TMPDIR" (path->string temporary))
       (putenv "GLOWCAP_DOWNLOAD" "1")
       (putenv "GLOWCAP_SKIP_DOWNLOAD" "0")
       (putenv "GLOWCAP_STRICT" "1")
       (check-false (resolve-cache-lib! #f))
       (check-equal? (directory-list temporary) '())
       ;; A missing local archive makes the first download fail in strict mode.
       ;; The next call must reach the same failure without waiting on the first.
       (putenv "GLOWCAP_CACHE_DIR" (path->string temporary))
       (putenv "GLOWCAP_ALLOW_INSECURE" "1")
       (putenv "GLOWCAP_RELEASE_BASE_URL" (string-append "file://" (path->string temporary) "/absent"))
       (for ([attempt (in-range 2)])
         (check-exn #rx"download failed" (lambda () (resolve-cache-lib! #f)))
         (check-false (for/or ([entry (in-directory temporary)])
                        (equal? (file-name-from-path entry) (string->path ".lock")))))))
   (lambda () (delete-directory/files temporary)))
  ;; With the sink installed, a load that fails still names the notes its
  ;; own resolution made.
  (check-exn
   #rx"library resolution: loading bare [^ ]*glowcap_notes_probe via the OS search path"
   (lambda ()
     (parameterize ([current-environment-variables (environment-variables-copy (current-environment-variables))])
       (environment-variables-set! (current-environment-variables) #"GLOWCAP_LIB_DIR" #f)
       (open-glowcap-archive "glowcap_notes_probe"))))
  ;; A set GLOWCAP_LIB_DIR is the only place searched, so an archive it lacks
  ;; is refused even when a later step could supply it. The retry `ffi-lib`
  ;; makes for a bare name skips the working directory.
  (define built (or (getenv "GLOWCAP_LIB_DIR") (zig-out-lib)))
  (define scratch (make-temporary-file "glowcap-lib~a" 'directory))
  (dynamic-wind
   void
   (lambda ()
     (parameterize ([current-environment-variables (environment-variables-copy (current-environment-variables))])
       (putenv "GLOWCAP_LIB_DIR" (path->string scratch))
       (check-exn #rx"GLOWCAP_LIB_DIR [^ ]* holds no [^ ]*glowcap_ocapn"
                  (lambda () (open-glowcap-archive "glowcap_ocapn"))))
     ;; A cached archive that does not load stops the search, even where
     ;; zig-out holds one that would.
     (parameterize ([current-environment-variables (environment-variables-copy (current-environment-variables))])
       (environment-variables-set! (current-environment-variables) #"GLOWCAP_LIB_DIR" #f)
       (putenv "GLOWCAP_CACHE_DIR" (path->string scratch))
       (define contract (load-contract))
       (define cached
         (build-path (cache-lib-dir contract (resolve-abi-version contract) (host-target-triple))
                     (ocapn-shared-marker contract)))
       (make-directory* (path-only cached))
       (call-with-output-file cached (lambda (out) (write-string "damaged" out)))
       (check-exn (lambda (error) (regexp-match? (regexp-quote (path->string cached)) (exn-message error)))
                  (lambda () (open-glowcap-archive "glowcap_ocapn"))))
     (when (and built (eq? (system-type) 'unix))
       (define suffix (bytes->string/utf-8 (system-type 'so-suffix)))
       (copy-file (build-path built (string-append "libglowcap_ocapn" suffix))
                  (build-path scratch (string-append "libglowcap_planted" suffix)))
       (parameterize ([current-directory scratch]
                      [open-notes (box '())])
         (check-false (open-bare-archive "libglowcap_planted" (open-notes) (lambda () #f))))))
   (lambda () (delete-directory/files scratch))))

;; Package-local contract (ADR-0023). Ships with the binding; not the monorepo.
(define-runtime-path resolve-contract "c-abi-resolve.json")
;; Dev-only: walk to a glowcap checkout when present (tests / in-tree).
(define-runtime-path package-private-dir ".")

(define (env-truthy? name)
  (define v (getenv name))
  (and v (member (string-downcase (string-trim v)) '("1" "true" "yes"))))

(define (soft-fail! msg)
  (cond
    [(env-truthy? "GLOWCAP_STRICT")
     (error 'glowcap msg)]
    [else
     (note! (format "~a (soft-fail)" msg))
     #f]))

;; Hygiene/security failures always fail closed (never gated on STRICT).
(struct exn:fail:glowcap-hard exn:fail ())
(define (hard-fail! msg)
  (raise (exn:fail:glowcap-hard
          (string-append "glowcap: " msg)
          (current-continuation-marks))))

(define (load-contract)
  (define c (call-with-input-file resolve-contract read-json))
  (unless (eq? (hash-ref c 'require_https #f) #t)
    (error 'glowcap "c-abi-resolve.json: require_https must be true"))
  (unless (eq? (hash-ref c 'require_checksum #f) #t)
    (error 'glowcap "c-abi-resolve.json: require_checksum must be true"))
  c)

;; Cold-cache network gate: a package outside a checkout downloads its version
;; unless GLOWCAP_SKIP_DOWNLOAD. A checkout downloads only with GLOWCAP_DOWNLOAD.
(define (want-release-fetch? root)
  (if root
      (env-truthy? "GLOWCAP_DOWNLOAD")
      (not (env-truthy? "GLOWCAP_SKIP_DOWNLOAD"))))

(define (apply-contract-template tmpl version target #:cache-base [cache-base ""])
  (string-replace
   (string-replace
    (string-replace tmpl "{version}" version #:all? #t)
    "{target}" target #:all? #t)
   "{cache_base}" cache-base #:all? #t))

;; The checkout this package runs from. Only this binding's own position in a
;; checkout counts, the directory that holds its copy of the contract. A search
;; through every directory above would let whoever can write to one of them, such
;; as a shared temporary directory holding an installed package, supply the
;; libraries this process loads.
(define (find-dev-root [private-dir package-private-dir])
  (define contract (load-contract))
  (define parts (explode-path (simplify-path private-dir #f)))
  (define position
    (drop-right (explode-path (hash-ref (hash-ref contract 'package_copies) 'racket)) 1))
  (define depth (length position))
  (and (> (length parts) depth)
       (equal? (take-right parts depth) position)
       (let ([root (apply build-path (drop-right parts depth))])
         (and (file-exists? (build-path root (hash-ref contract 'checkout_marker)))
              (file-exists? (build-path root (hash-ref contract 'version_header)))
              root))))

;; Whether a library named without a path is refused on `host-os`, the system
;; half of a release target. The loaders there search the working directory for
;; one, so a library planted there would load.
(define (bare-name-refused? host-os)
  (and (member host-os (hash-ref (load-contract) 'bare_name_refused_os)) #t))

(define (resolve-abi-version contract [root (find-dev-root)])
  (cond
    [root
     (define header-rel (hash-ref contract 'version_header))
     (define header (build-path root header-rel))
     (define text (with-handlers ([exn:fail? (λ (_) #f)])
                    (file->string header)))
     (cond
       [(not text) (hash-ref contract 'abi_version)]
       [else
        (define (macro name default)
          (define rx (pregexp (format "#define\\s+~a\\s+(\\d+)" name)))
          (define m (regexp-match rx text))
          (if m (string->number (cadr m)) default))
        (format "~a.~a.~a"
                (macro "GLOWCAP_VERSION_MAJOR" 0)
                (macro "GLOWCAP_VERSION_MINOR" 1)
                (macro "GLOWCAP_VERSION_PATCH" 0))])]
    [else (hash-ref contract 'abi_version)]))

;; All host aliases from tools/c-abi/c-abi-host-aliases.json (source_check per-port presence).
(define host-alias-corpus
  '("x86_64" "amd64" "x64"
    "aarch64" "arm64"
    "macos" "darwin" "macosx" "Darwin"
    "linux" "Linux"
    "windows" "win32"))

(define (host-target-triple)
  ;; Normalize host aliases to zig build c-sdk-pack triples
  ;; (`tools/c-abi/c-abi-host-aliases.json`). Rust uses CARGO_CFG_* which
  ;; already emit those names. Corpus kept in host-alias-corpus.
  (define arch
    (case (system-type 'arch)
      [(x86_64 amd64 x64) "x86_64"]
      [(aarch64 arm64) "aarch64"]
      [else (symbol->string (system-type 'arch))]))
  (define zig-os
    (case (system-type 'os*)
      [(macosx darwin) "macos"]
      [(linux) "linux"]
      [(windows win32) "windows"]
      [else (symbol->string (system-type 'os*))]))
  ;; Touch corpus so the binding keeps every alias string (incl. Darwin/Linux).
  (void host-alias-corpus)
  (string-append arch "-" zig-os))

(define (ocapn-shared-marker [contract (load-contract)])
  ;; Load-time bindings open shared libs; marker matches Python/TS, not Rust's .a.
  (define stem (hash-ref contract 'marker_shared_stem))
  (case (system-type)
    [(macosx) (string-append "lib" stem ".dylib")]
    [(windows) (string-append stem ".dll")]
    [else (string-append "lib" stem ".so")]))

(define (env-path name)
  (define value (getenv name))
  (and value (not (string=? value "")) (string->path value)))

(define (complete-cache-path? path)
  (and (complete-path? path)
       ;; Racket treats C:cache as complete, but Windows resolves it on drive C's current directory.
       (or (not (eq? 'windows (path-convention-type path)))
           (not (regexp-match? #rx#"^[a-zA-Z]:($|[^/\\\\])" (path->bytes path))))))

(define (cache-lib-dir contract version target)
  (define base
    (or (env-path "GLOWCAP_CACHE_DIR")
        (for/or ([name '("XDG_CACHE_HOME" "HOME" "USERPROFILE")])
          (define location (env-path name))
          (and location (complete-cache-path? location)
               (if (equal? name "XDG_CACHE_HOME")
                   (build-path location "glowcap" "c-abi")
                   (build-path location ".cache" "glowcap" "c-abi"))))))
  (and base
       (string->path (apply-contract-template (hash-ref contract 'cache_layout) version target
                                              #:cache-base (path->string (simplify-path base #f))))))

(define (require-https? base)
  (or (string-prefix? base "https://")
      (env-truthy? "GLOWCAP_ALLOW_INSECURE")
      (hard-fail! (format "refusing non-HTTPS release base URL: ~a" base))))

(define (curl-tls-args url)
  (if (and (env-truthy? "GLOWCAP_ALLOW_INSECURE")
           (not (string-prefix? url "https://")))
      '()
      '("--proto" "=https" "--tlsv1.2")))

(define (curl-download curl url dest ua max-bytes stall-seconds)
  ;; -q must be first: user curl configuration cannot change loader policy.
  (define stall (number->string stall-seconds)) ; how long the server may stay silent
  (apply system* curl "-q" "-gfsSL"
         (append (curl-tls-args url)
                 (list "--connect-timeout" stall "--speed-limit" "1" "--speed-time" stall
                       "--max-filesize" (number->string max-bytes)
                       "-A" ua
                       "-o" (path->string dest) "--" url))))

(module* download-test-support #f
  (provide curl-download))

;; The whole line is parsed, including any " -> target" tail. Stripping that
;; tail first would truncate a regular file whose own name contains " -> ",
;; and the traversal check would then run on a prefix of the name tar actually
;; extracts. Link entries need no strip: they are refused for their kind,
;; whatever their name parses to.
(define (tar-tv-member line)
  (define parts (string-split line))
  (define digits? (lambda (value) (regexp-match? #px"^[0-9]+$" value)))
  ;; The owner columns must be numeric. The listing is taken with
  ;; `--numeric-owner`, and this refuses one that is not: a tar that
  ;; ignores the flag, or an owner name containing a space, turns one field into
  ;; several and shifts every later column. That shift moves where the member
  ;; name begins, so the name reconstructs wrong, misses the prefix test, and
  ;; the member is skipped before its kind is ever checked.
  (define numeric-owner?
    (lambda (value) (regexp-match? #px"^[0-9]+/[0-9]+$" value)))
  (define clock-or-year?
    (lambda (value)
      (regexp-match? #px"^([0-9]{2}:[0-9]{2}(:[0-9]{2})?|[0-9]{4})$" value)))
  (define start
    (cond
      ;; GNU tar: mode owner/group size YYYY-MM-DD HH:MM name...
      [(and (>= (length parts) 6)
            (numeric-owner? (list-ref parts 1))
            (digits? (list-ref parts 2))
            (regexp-match? #px"^[0-9]{4}-[0-9]{2}-[0-9]{2}$" (list-ref parts 3))
            (clock-or-year? (list-ref parts 4)))
       5]
      ;; BSD tar: mode links owner group size Mon DD HH:MM name...
      [(and (>= (length parts) 9)
            (digits? (list-ref parts 1))
            (digits? (list-ref parts 2))
            (digits? (list-ref parts 3))
            (digits? (list-ref parts 4))
            (member (list-ref parts 5) '("Jan" "Feb" "Mar" "Apr" "May" "Jun"
                                         "Jul" "Aug" "Sep" "Oct" "Nov" "Dec"))
            (digits? (list-ref parts 6))
            (clock-or-year? (list-ref parts 7)))
       8]
      [else #f]))
  (and start
       (< start (length parts))
       (cons (string-ref line 0) (string-join (list-tail parts start) " "))))

(define (tar-listing-violation listing extract-prefix)
  (define prefix-slash (string-append extract-prefix "/"))
  (let loop ([lines (string-split listing "\n")])
    (cond
      [(null? lines) #f]
      [(zero? (string-length (car lines))) (loop (cdr lines))]
      [else
       ;; Named `entry`, not `member`: shadowing `member` here would break the
       ;; traversal check below, which applies the list procedure.
       (define entry (tar-tv-member (car lines)))
       (cond
         [(not entry)
          (format (string-append "unrecognized tar listing format "
                                 "(need GNU or BSD tar; got: ~a)\n"
                                 "  install GNU tar, or set GLOWCAP_LIB_DIR "
                                 "to a directory you extracted yourself")
                  (car lines))]
         [else
          (define kind (car entry))
          ;; `tar -czf x .` stores every member as `./lib/…`. Without this the
          ;; prefix test below matches nothing and the whole archive passes
          ;; unexamined, which is not the same as passing.
          (define raw-name (cdr entry))
          (define stripped
            (if (string-prefix? raw-name "./") (substring raw-name 2) raw-name))
          ;; A link's printed name carries its target, and tar spells the two kinds
          ;; differently: a symlink as `lib -> /etc`, a hard link as `lib link to real`.
          ;; Strip whichever tail belongs to this kind, and only for that kind, so a link
          ;; *named* the prefix is still recognized as being under it. Without this the
          ;; reconstructed name matches neither `lib` nor `lib/...`, the member is skipped
          ;; before the kind test, and a link named exactly `lib` is extracted as the
          ;; library directory. A regular file whose own name contains either separator
          ;; must keep its whole name, which is why the strip is conditioned on the kind.
          (define name
            (let ([separator (cond [(char=? kind #\l) " -> "]
                                   [(char=? kind #\h) " link to "]
                                   [else #f])])
              (if separator
                  (car (string-split stripped separator #:trim? #f))
                  stripped)))
          (cond
            [(and (not (equal? name extract-prefix))
                  (not (string-prefix? name prefix-slash)))
             (loop (cdr lines))]
            [(not (or (char=? kind #\-) (char=? kind #\d)))
             (format "refusing non-file tar member: ~a" name)]
            [(or (string-prefix? name "/")
                 (member ".." (string-split name "/")))
             (format "refusing unsafe tar member: ~a" name)]
            [else (loop (cdr lines))])])])))

;; List members, reject traversal/links under extract_prefix, then extract.
;; Refuse/link hard-fail; tar list failure soft-fails (tooling).
(define (safe-extract-prefix! tar tarball-path stage extract-prefix)
  ;; One environment for both tar calls: `TAR_OPTIONS` could otherwise add
  ;; flags to an extract the listing was never validated against.
  (define env (environment-variables-copy (current-environment-variables)))
  (environment-variables-set! env #"LC_ALL" #"C")
  (environment-variables-set! env #"TAR_OPTIONS" #f)
  (define-values (sp stdout stdin stderr)
    (parameterize ([current-environment-variables env])
      (subprocess #f #f 'stdout tar "--numeric-owner" "-tvzf" (path->string tarball-path))))
  (define listing (port->string stdout))
  (close-input-port stdout)
  (close-output-port stdin)
  (subprocess-wait sp)
  (cond
    [(not (zero? (subprocess-status sp)))
     (soft-fail! "tar list failed")
     #f]
    [else
     (define violation (tar-listing-violation listing extract-prefix))
     (when violation (hard-fail! violation))
     (or (parameterize ([current-environment-variables env])
           (system* tar "-xzf" (path->string tarball-path)
                    "-C" (path->string stage)
                    "--no-same-owner" extract-prefix))
         (hard-fail! "tar extract failed"))]))

(module* archive-hygiene-test-support #f
  (provide tar-listing-violation))

(define (sha256-hex path)
  (define sha (or (find-executable-path "sha256sum")
                  (find-executable-path "shasum")))
  (and sha
       (let ([args (if (regexp-match? #rx"shasum" (path->string sha))
                       (list "-a" "256" (path->string path))
                       (list (path->string path)))])
         (define-values (sp stdout stdin stderr)
           (apply subprocess #f #f 'stdout sha args))
         (define out (port->string stdout))
         (close-input-port stdout)
         (close-output-port stdin)
         (subprocess-wait sp)
         (and (zero? (subprocess-status sp))
              (let ([toks (string-split out)])
                (and (pair? toks) (string-downcase (car toks))))))))

(define (sums-expect-for sums-path tarball)
  (let loop ([lines (file->lines sums-path)])
    (cond
      [(null? lines) #f]
      [else
       (define parts (string-split (car lines)))
       (define name (and (>= (length parts) 2) (cadr parts)))
       (define name* (and name
                          (if (string-prefix? name "*")
                              (substring name 1)
                              name)))
       (if (and name* (equal? name* tarball))
           (string-downcase (car parts))
           (loop (cdr lines)))])))

;; Language-native download (curl+tar). HTTPS-only, required SHA256SUMS, extract
;; only extract_prefix/. Ships with the package; does not need the monorepo
;; operator shell helper. Callers pass version/target/cache-lib once and no
;; second walk.
(define (try-download-into-cache! contract version target cache-lib)
  (define base (or (getenv "GLOWCAP_RELEASE_BASE_URL")
                   (hash-ref contract 'default_release_base_url)))
  (define tag (apply-contract-template
               (hash-ref contract 'release_tag_template)
               version target))
  (define tarball (apply-contract-template
                   (hash-ref contract 'tarball_template)
                   version target))
  (define extract-prefix (hash-ref contract 'extract_prefix))
  (define url (format "~a/~a/~a" base tag tarball))
  (define cache-root (path-only cache-lib))
  (define curl (find-executable-path "curl"))
  (define tar (find-executable-path "tar"))
  (define ua (hash-ref contract 'user_agent))
  (define max-bytes (hash-ref contract 'max_tarball_bytes))
  (define max-sums (hash-ref contract 'max_sums_bytes))
  (define stall-seconds (hash-ref contract 'stall_seconds))
  (define (swallow-or-raise e)
    (cond
      [(exn:fail:glowcap-hard? e) (raise e)]
      [(env-truthy? "GLOWCAP_STRICT") (raise e)]
      [else (void)]))
  (define (under-lock! stage)
    (define marker (build-path cache-lib (ocapn-shared-marker contract)))
    (unless (file-exists? marker)
      (define tarball-path (build-path stage tarball))
      (eprintf "glowcap: downloading ~a\n" url)
      (unless (curl-download curl url tarball-path ua max-bytes stall-seconds)
        (when (file-exists? tarball-path) (delete-file tarball-path))
        (soft-fail! (format "download failed: ~a" url)))
      (when (file-exists? tarball-path)
        (define sums-path (build-path stage "SHA256SUMS"))
        (define sums-url (format "~a/~a/SHA256SUMS" base tag))
        (unless (curl-download curl sums-url sums-path ua max-sums stall-seconds)
          (when (file-exists? tarball-path) (delete-file tarball-path))
          (when (file-exists? sums-path) (delete-file sums-path))
          (hard-fail! "checksum required before extract: SHA256SUMS download failed"))
        (when (file-exists? sums-path)
          (define expect (sums-expect-for sums-path tarball))
          (define got (sha256-hex tarball-path))
          (cond
            [(not expect)
             (when (file-exists? tarball-path) (delete-file tarball-path))
             (hard-fail! (format "SHA256SUMS has no entry for ~a" tarball))]
            [(not got)
             (when (file-exists? tarball-path) (delete-file tarball-path))
             (soft-fail! "sha256sum/shasum not on PATH; cannot verify C ABI tarball")]
            [(not (equal? got expect))
             (when (file-exists? tarball-path) (delete-file tarball-path))
             (hard-fail! (format "SHA256 mismatch for ~a" tarball))]
            [else
             (define untar-ok
               (safe-extract-prefix! tar tarball-path stage extract-prefix))
             (define extracted (build-path stage extract-prefix))
             (cond
               [(not untar-ok)
                ;; tar list soft-failed inside safe-extract-prefix!
                (void)]
               [(not (file-exists? (build-path extracted (ocapn-shared-marker contract))))
                (hard-fail! (format "tarball missing shared library in ~a/" extract-prefix))]
               [else
                (when (directory-exists? cache-lib)
                  (delete-directory/files cache-lib #:must-exist? #f))
                (rename-file-or-directory extracted cache-lib)])])))))
  (unless curl
    (soft-fail! "curl not on PATH; cannot download C ABI archives"))
  (unless tar
    (soft-fail! "tar not on PATH; cannot extract C ABI archives"))
  (when (and curl tar cache-root (require-https? base))
    (with-handlers ([exn:fail? swallow-or-raise])
      (make-directory* cache-root)
      (define incoming (build-path cache-root ".incoming"))
      (call-with-output-file* (build-path cache-root ".install.lock")
        #:exists 'append
        (lambda (lock)
          (let lock-loop ([n 0])
            (cond
              [(port-try-file-lock? lock 'exclusive)
               (dynamic-wind
                (lambda ()
                  (delete-directory/files incoming #:must-exist? #f)
                  (make-directory incoming))
                (lambda () (under-lock! (make-temporary-directory "racket-~a" #:base-dir incoming)))
                (lambda () (delete-directory/files incoming #:must-exist? #f)))]
              [(>= n 300) (soft-fail! "timed out waiting for cache lock")]
              [else (sleep 0.1) (lock-loop (add1 n))])))))))

(define (zig-out-lib)
  ;; In-tree checkout: discoverable glowcap checkout → zig-out/lib.
  (define root (find-dev-root))
  (and root (build-path root "zig-out" "lib")))

(define (resolve-cache-lib! zig-out-dir)
  ;; Soft-fail download when the cache is cold (or when GLOWCAP_DOWNLOAD=1
  ;; refreshes even with zig-out present). Returns the cache lib path when the
  ;; shared-lib marker is present afterwards, else #f.
  (define contract (load-contract))
  (define root (find-dev-root))
  (define version (resolve-abi-version contract root))
  (define target (host-target-triple))
  (define cache-lib (cache-lib-dir contract version target))
  (define marker (and cache-lib (build-path cache-lib (ocapn-shared-marker contract))))
  (define zig-marker
    (and zig-out-dir (build-path zig-out-dir (ocapn-shared-marker contract))))
  (cond
    [(not cache-lib) #f]
    [(file-exists? marker) cache-lib]
    [(and zig-marker (file-exists? zig-marker) (env-truthy? "GLOWCAP_DOWNLOAD"))
     (try-download-into-cache! contract version target cache-lib)
     (and (file-exists? marker) cache-lib)]
    [(or (not zig-marker) (not (file-exists? zig-marker)))
     (when (want-release-fetch? root)
       (try-download-into-cache! contract version target cache-lib))
     (and (file-exists? marker) cache-lib)]
    [else #f]))

;; Publishable cascade (ADR-0023): configure first (never downloads), then
;; abi-versioned cache, then optional in-tree zig-out (find-dev-root), then bare
;; name. A set GLOWCAP_LIB_DIR is the only place searched: an archive missing
;; from it fails and never falls through to another source. An archive present
;; in the cache or zig-out is the one opened, so its load failure is raised.
;; On Windows the shared archive is `{stem}.dll` (no `lib` prefix). Windows and
;; macOS refuse a bare name, because their loaders also search the working
;; directory for one, matching Python/TS.
(define (open-glowcap-archive stem #:fail [fail #f])
  (define notes (box '()))
  (parameterize ([open-notes notes])
    (open-resolved-archive stem notes fail)))

(define (open-resolved-archive stem notes fail)
  (define name
    (case (system-type)
      [(windows) stem]
      [else (string-append "lib" stem)]))
  (define configured
    (let ([dir (getenv "GLOWCAP_LIB_DIR")])
      (and dir (not (string=? dir "")) dir)))
  (cond
    [configured
     (or (open-present-archive configured name)
         (if fail
             (fail)
             (error 'glowcap "GLOWCAP_LIB_DIR (~a) holds no ~a" configured name)))]
    [else
     (define zig-out (zig-out-lib))
     (or (open-present-archive (resolve-cache-lib! zig-out) name)
         (open-present-archive zig-out name)
         (open-bare-archive name notes fail))]))

;; Open the archive `directory` holds, raising its load failure, or return #f
;; when the directory is absent or lacks it.
(define (open-present-archive directory name)
  (define file (string-append name (bytes->string/utf-8 (system-type 'so-suffix))))
  (define path (and directory (build-path directory file)))
  (and path (file-exists? path) (ffi-lib path)))

(define (open-bare-archive name notes fail)
  (cond
    [(bare-name-refused? (last (string-split (host-target-triple) "-")))
     (if fail
         (fail)
         (error 'glowcap
                "could not resolve an absolute path for ~a; set GLOWCAP_LIB_DIR or populate the abi-versioned cache (a bare library name is refused on this system, where the loader also searches the working directory)"
                name))]
    [else
     (note! (format "loading bare ~a via the OS search path" name))
     ;; After the OS search, `ffi-lib` opens a relative name against
     ;; `current-directory`. Point that at this package.
     (parameterize ([current-directory package-private-dir])
       (ffi-lib name #:fail
                (or fail
                    (lambda ()
                      (error 'glowcap
                             "could not load ~a from the abi-versioned cache, zig-out/lib, or the system library path~a"
                             name
                             (apply string-append
                                    (for/list ([note (in-list (reverse (unbox notes)))])
                                      (format "\n  library resolution: ~a" note))))))))]))
