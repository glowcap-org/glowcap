#lang racket/base
;; Completed live-session barriers and session-opening timings for the site.
;; site_report.rkt owns execution and splicing; these functions only parse/render.
(require racket/list racket/string racket/format "site_chart.rkt")
(provide parse-live parse-stages sessions-region opening-region)

(define (parse-live out)
  (define rows
    (for/list ([m (regexp-match* #px"peer_scaling phase2 n=(\\d+) ok=true live=(\\d+) shards=(\\d+) server_rss_kb_before=(\\d+) server_rss_kb_after=(\\d+) server_rss_delta_kb=(\\d+) client_rss_kb=(\\d+) elapsed_ms=(\\d+)"
                                out #:match-select values)])
      (define row (map string->number (cdr m)))
      (unless (and (positive? (car row)) (= (car row) (cadr row))
                   (>= (list-ref row 4) (list-ref row 3))
                   (= (- (list-ref row 4) (list-ref row 3)) (list-ref row 5)))
        (error 'site-sessions "inconsistent completed-session row"))
      row))
  (unless (equal? (map car rows) '(1000 10000 50000 100000 500000))
    (error 'site-sessions "capacity report requires every completed barrier through 500000"))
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
  (string-append
   "\n<p class=\"bench-note\">The server keeps all sessions open while a second process acts as the clients. The memory columns show resident memory (RSS) before and after the connections open. They exclude kernel socket buffers.</p>\n"
   (table '("live sessions" "server before (KiB)" "server after (KiB)" "added KiB/session" "clients (KiB)" "elapsed (s)")
          (for/list ([r (in-list live)])
            (list (commas (car r)) (commas (list-ref r 3)) (commas (list-ref r 4))
                  (~r (/ (list-ref r 5) (car r)) #:precision 2)
                  (commas (list-ref r 6)) (~r (/ (list-ref r 7) 1000) #:precision 3))))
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
