#lang racket/base
;; Completed live-session barriers and session-opening timings for the site.
;; site_report.rkt owns execution and splicing; these functions only parse/render.
(require racket/list racket/string racket/format "site_chart.rkt")
(provide parse-live parse-stages sessions-region opening-region)

(struct capacity (transport count server-base server-live client-base client-live ms))

(define (parse-live out)
  (define rows
    (for/list ([m (regexp-match* #px"peer_scaling phase2 transport=(tcp|noise-tcp) n=(\\d+) ok=true live=(\\d+) shards=32 server_rss_kb_before=(\\d+) server_rss_kb_after=(\\d+) server_rss_delta_kb=(\\d+) client_rss_kb_before=(\\d+) client_rss_kb_after=(\\d+) elapsed_ms=(\\d+)"
                                out #:match-select values)])
      (define-values (count live before after delta base clients ms)
        (apply values (map string->number (cddr m))))
      (unless (and (= count live) (= (- after before) delta) (>= clients base))
        (error 'site-sessions "inconsistent completed-session row"))
      (capacity (cadr m) count before after base clients ms)))
  (unless (equal? (for/list ([r rows]) (cons (capacity-transport r) (capacity-count r)))
                  (for*/list ([transport '("tcp" "noise-tcp")] [n '(1000 10000 50000 100000 500000)])
                    (cons transport n)))
    (error 'site-sessions "both transports must complete every 32-shard barrier through 500000"))
  rows)

(define (parse-stages out)
  (define rows (make-hash))
  (for ([m (regexp-match* #px"session-stage transport=(tcp|noise-tcp) stage=(\\S+) samples=3000 warmup=300 p50_ns=(\\d+) p99_ns=(\\d+) mean_ns=(\\d+)"
                          out #:match-select values)])
    (define key (cons (cadr m) (caddr m)))
    (when (hash-has-key? rows key) (error 'site-sessions "duplicate stage ~a" key))
    (hash-set! rows key (map string->number (drop m 3))))
  rows)

(define (sessions-region live opens stages table)
  (define (mib kb) (~r (/ kb 1024) #:precision 1))
  (string-append
   "\n<p class=\"bench-note\">The server shares one identity across 32 shards. The load process keeps a separate Host and identity per client. RSS excludes kernel socket buffers. Elapsed time covers the whole batch through the last verified reply.</p>\n"
   (table '("transport" "sessions" "server MiB before" "after" "added KiB/session" "clients MiB before" "after" "elapsed (s)")
          (for/list ([r live])
            (list (capacity-transport r) (commas (capacity-count r))
                  (mib (capacity-server-base r)) (mib (capacity-server-live r))
                  (~r (/ (- (capacity-server-live r) (capacity-server-base r)) (capacity-count r)) #:precision 2)
                  (mib (capacity-client-base r)) (mib (capacity-client-live r))
                  (~r (/ (capacity-ms r) 1000) #:precision 3))))
   (opening-region opens stages table)))

(define (opening-region opens stages table)
  (string-append
   "\n<p class=\"bench-note\">How long until you can call the first object? On loopback, a fresh client connects, fetches a reference and closes. Each run uses 300 warmups and 3,000 samples, with one core per side.</p>\n"
   (table '("transport" "interval" "median (µs)" "p99 (µs)" "mean (µs)")
          (for*/list ([transport '("tcp" "noise-tcp")]
                      [stage '("ready" "connect" "fetch" "close" "total" "control")])
            (define times
              (if (equal? stage "control")
                  (let ([r (hash-ref opens (string-append transport ":session-open"))])
                    (for/list ([key '(p50 p99 mean)]) (hash-ref r key)))
                  (hash-ref stages (cons transport stage))))
            (list* transport stage
                   (for/list ([t times]) (~r (/ t 1000) #:precision 2)))))
   "\n<p class=\"bench-note\">Ready spans client creation through the first successful fetch. Total includes close. The control repeats the full cycle with just one timer. Each percentile comes from individual samples, so the columns won’t add up.</p>\n"))
