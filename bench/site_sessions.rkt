#lang racket/base
;; Completed live-session barriers and session-opening timings for the site.
;; site_report.rkt owns execution and splicing; these functions only parse/render.
(require racket/list racket/string racket/format "site_chart.rkt")
(provide parse-live sessions-region)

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

(define (sessions-region live opens table)
  (string-append
   "\n<p class=\"bench-note\">The server keeps all sessions open while a second process acts as the clients. The memory columns show resident memory (RSS) before and after the connections open. They exclude kernel socket buffers.</p>\n"
   (table '("live sessions" "server before (KiB)" "server after (KiB)" "added KiB/session" "clients (KiB)" "elapsed (s)")
          (for/list ([r (in-list live)])
            (list (commas (car r)) (commas (list-ref r 3)) (commas (list-ref r 4))
                  (~r (/ (list-ref r 5) (car r)) #:precision 2)
                  (commas (list-ref r 6)) (~r (/ (list-ref r 7) 1000) #:precision 3))))
   "\n<p class=\"bench-note\">The next test times one complete connection, from opening the socket through the handshake, fetching the first object and closing the socket. The client and server each run on a separate core.</p>\n"
   (table '("transport" "median (µs)" "p99 (µs)" "mean (µs)")
          (for/list ([transport '("tcp" "noise-tcp")])
            (define r (hash-ref opens (string-append transport ":session-open")))
            (cons transport
                  (for/list ([key '(p50 p99 mean)])
                    (~r (/ (hash-ref r key) 1000) #:precision 2)))))))
