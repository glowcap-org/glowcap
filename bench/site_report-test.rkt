#lang racket/base
;; Checks for site_report.rkt's parsers and renderers and site_machine.rkt's
;; wait for a quiet machine, run by `zig build check`, or:
;;   racket bench/site_report-test.rkt
;; No benches run here, the fixtures are captured ReleaseFast output, so the
;; parsers work without a build. Exit code is nonzero on any failure.
(require rackunit rackunit/text-ui racket/file (file "site_report.rkt") (file "site_machine.rkt"))

(define codec-out
  (string-append
   "encode codec=syrup iters=200000 frame_bytes=70 ns_per_op=133.7 mb_per_sec=524 mode=fast samples=5\n"
   "decode codec=syrup iters=200000 frame_bytes=70 ns_per_op=93.0 mb_per_sec=752 mode=fast samples=5\n"
   "encode codec=capnp iters=200000 frame_bytes=264 ns_per_op=173.1 mb_per_sec=1525 mode=fast samples=5\n"
   "decode codec=capnp iters=200000 frame_bytes=264 ns_per_op=58.3 mb_per_sec=4531 mode=fast samples=5\n"
   "dispatch turns=50000 ns_per_turn=179.1 turns_per_sec=5582434 samples=5\n"
   "sparse_import_table inserts=100000 ns_per_insert=37.4 samples=5\n"))

(define fv-out
  (string-append
   "frame_view iterations=1000000 bytes=27 checksum=27000000\n"
   "model_layout Argument=88 Message=208 Reference=80 Resolution=96\n"
   "wire_path turns=1024 total_allocs=1024 per_turn=1\n"))

(define peer-out
  (string-append
   "peer_scaling scenario=idle sample=2000 inline_struct_bytes=728 heap_per_peer_bytes=0.0 bytes_per_conn=728.0 mem_at_500k_gib=0.339\n"
   "peer_scaling scenario=warmed sample=2000 inline_struct_bytes=728 heap_per_peer_bytes=608.0 bytes_per_conn=1336.0 mem_at_500k_gib=0.622\n"
   "peer_scaling scenario=active16 sample=2000 inline_struct_bytes=728 heap_per_peer_bytes=1016.0 bytes_per_conn=1744.0 mem_at_500k_gib=0.812\n"))

(define goblins-md
  (apply string-append
         "| suite | backend | p50 | p99 | p999 | rps | conn | per_conn |\n"
         (for/list ([s '("echo" "registry" "mint" "taskboard")] [g '(0.36 0.66 0.73 1.35)] [gr '(2077 1176 1145 614)]
                    [p '(0.06 0.12 0.11 0.23)] [pr '(15117 8118 8205 2430)]
                    [t '(0.07 0.13 0.12 0.24)] [tr '(13900 7600 7900 2300)])
           (format (string-append "| ~a | goblins | ~a | 2.0 | 6.0 | ~a | 3.7 | 2.2 |\n"
                                   "| ~a | glowcap | ~a | 0.3 | 0.5 | ~a | 7.0 | 4.0 |\n"
                                   "| ~a | glowcap-tt | ~a | 0.3 | 0.5 | ~a | 7.0 | 5.0 |\n")
                   s g gr s p pr s t tr))))

(define loam-out
  (string-append
   "footprint conversations=64 message_bytes=256 objects=320 record_bytes=1 cold_zig_heap_bytes=1 resident_bytes=0\n"
   "footprint conversations=64 message_bytes=4096 objects=320 record_bytes=1099776 cold_zig_heap_bytes=65992 resident_bytes=0\n"
   "hot conversations=64 message_bytes=4096 ops=128 reads=0 writes=0 elapsed_ns=335250 p50_ns=1500 p99_ns=2100\n"
   "cold conversations=64 message_bytes=4096 ops=128 reads=128 writes=0 elapsed_ns=1155458 p50_ns=7700 p99_ns=19750\n"
   "edit-unrelated-read conversations=64 message_bytes=4096 ops=128 reads=0 writes=128 elapsed_ns=1 p50_ns=9 p99_ns=9\n"
   "edit conversations=64 message_bytes=4096 ops=128 reads=0 writes=128 elapsed_ns=12011250 p50_ns=1586917 p99_ns=1709125\n"
   "restart conversations=64 message_bytes=4096 reads=1 elapsed_ns=6827292\n"))

(define snap-out
  (string-append
   "snapshot_by_objects k=64 m=256 snapshot_ns=1125 ns_per_object=17.6 restore_ns=2292\n"
   "snapshot_by_objects k=256 m=256 snapshot_ns=5500 ns_per_object=21.5 restore_ns=10250\n"
   "snapshot_by_bytes k=1024 m=64 snapshot_ns=23459 ns_per_object=22.9\n"
   "snapshot_by_bytes k=1024 m=16384 snapshot_ns=26375 ns_per_object=25.8\n"))

(define gsnap-out
  (string-append
   "goblins_snapshot_by_objects k=64 m=256 snapshot_ns=7750 ns_per_object=121 restore_ns=3667\n"
   "goblins_snapshot_by_objects k=256 m=256 snapshot_ns=37750 ns_per_object=147 restore_ns=13500\n"
   "goblins_snapshot_by_bytes k=1024 m=64 snapshot_ns=171625 ns_per_object=168\n"
   "goblins_snapshot_by_bytes k=1024 m=16384 snapshot_ns=167041 ns_per_object=163\n"))

(define iroh-out
  (apply string-append
         (for*/list ([transport '("tcp" "noise-tcp" "iroh")] [call '("greet" "report")])
           (define latency (+ (cond [(equal? transport "tcp") 43750]
                                    [(equal? transport "noise-tcp") 53200]
                                    [else 155209])
                              (if (equal? call "report") 10000 0)))
           (format "roundtrip transport=~a call=~a calls=3000 warmup=300 p50_ns=~a p99_ns=251958 mean_ns=158251 rps=6319 mode=fast\n" transport call latency))))

;; Every implementation prints a greet line and a report line; the report
;; figures sit 5 µs above greet here so each cell is distinguishable.
(define (capnp-out cpp tcp rust)
  (define (lines transport codec p50)
    (format (string-append
             "roundtrip transport=~a~a call=greet calls=3000 warmup=300 p50_ns=~a p99_ns=30000 mean_ns=19500 rps=51000 mode=release busy_poll_us=0 pin=yes\n"
             "roundtrip transport=~a~a call=report calls=3000 warmup=300 p50_ns=~a p99_ns=30000 mean_ns=19500 rps=51000 mode=release busy_poll_us=0 pin=yes\n")
            transport codec p50 transport codec (+ p50 5000)))
  (string-append (lines "capnp-rust" "" rust)
                 (lines "capnp-cpp" "" cpp)
                 (lines "tcp" " codec=syrup" tcp)
                 (lines "tcp" " codec=capnp" (+ tcp 100))))

(define langs-md
  (string-append
   "| client | runtime | p50 ms | p99 ms | p999 ms | mean ms | req/s | setup ms/conn | mem KiB/conn | cold ms |\n"
   "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |\n"
   "| zig | zig | 0.76 | 0.91 | 0.91 | 0.80 | 1262 | 4.91 | 144.0 | 15.47 |\n"
   "| python | cpython/3.13.5 | 0.69 | 1.09 | 1.09 | 0.71 | 1513 | 7.09 | 6.0 | 45.40 |\n"
   "| goblins-ref | racket-cs/goblins | 1.33 | 2.56 | 2.56 | 1.48 | 768 | 8.93 | 34.0 | 394.88 |\n"))

(define suite
  (test-suite "site_report parsers + renderers"
    (test-case "codec"
      (define c (parse-codec codec-out))
      (check-equal? (length (hash-ref c 'rows)) 4)
      (check-equal? (hash-ref c 'dispatch_tps) 5582434)
      (check-equal? (hash-ref c 'sparse_ns) 37.4)
      (check-equal? (hash-ref c 'samples) 5)
      (check-equal? (car (hash-ref c 'rows)) (list "encode" "syrup" 70 133.7 524))
      (check-true (regexp-match? #px"<svg" (codec-region c)))
      (check-true (regexp-match? #px"median of 7 batches"
                                (codec-region (parse-codec (regexp-replace* #px"samples=5" codec-out "samples=7")))))
      (check-exn exn:fail? (lambda () (parse-codec (regexp-replace* #px" samples=5" codec-out ""))))
      (check-exn exn:fail? (lambda () (parse-codec (regexp-replace* #px"samples=5" codec-out "samples=0")))))
    (test-case "codec rejects a partial or mixed sampling method"
      (for ([suffix '("" " samples=1")])
        (check-exn exn:fail?
                   (lambda ()
                     (parse-codec (regexp-replace #px"ns_per_insert=37.4 samples=5" codec-out
                                                 (string-append "ns_per_insert=37.4" suffix)))))))
    (test-case "frame-view"
      (define fv (parse-frameview fv-out))
      (check-equal? (hash-ref fv 'per_turn) 1)
      (check-equal? (hash-ref fv 'arg) 88)
      (check-equal? (hash-ref fv 'msg) 208)
      (check-equal? (hash-ref fv 'iters) 1000000)
      (check-true (regexp-match? #px"<table" (frameview-region fv))))
    (test-case "peer-scaling"
      (define rows (parse-peer peer-out))
      (check-equal? (length rows) 3)
      (check-equal? (car rows) (list "idle" 728.0 0.339))
      (check-equal? (caddr rows) (list "active16" 1744.0 0.812))
      (check-false (regexp-match? #px"```" (peer-region rows))))
    (test-case "goblins"
      (define g (parse-goblins-md goblins-md))
      (check-equal? (car (hash-ref (hash-ref g "echo") 'goblins)) 0.36)
      (check-equal? (cdr (hash-ref (hash-ref g "echo") 'goblins)) 2077)
      (check-equal? (cdr (hash-ref (hash-ref g "taskboard") 'glowcap)) 2430)
      ;; The third series, glowcap with time-travel on for all actors, parses
      ;; (the longer backend name must not be swallowed by the `glowcap` prefix).
      (check-equal? (car (hash-ref (hash-ref g "echo") 'glowcap-tt)) 0.07)
      (check-equal? (cdr (hash-ref (hash-ref g "taskboard") 'glowcap-tt)) 2300)
      (define region (goblins-region g))
      (check-true (regexp-match? #px"bench-legend" region))
      (check-true (regexp-match? #px"glowcap binding \\+ time-travel" region))
      (check-true (regexp-match? #px"glowcap with snapshots p50" region)))
    (test-case "snapshot"
      (define p (parse-snapshot snap-out))
      (define g (parse-goblins-snapshot gsnap-out))
      (check-equal? (length (hash-ref p 'by_objects)) 2)
      (check-equal? (car (hash-ref p 'by_objects)) (list 64 1125 2292))
      (check-equal? (car (hash-ref g 'by_objects)) (list 64 7750 3667))
      (define region (snapshot-region p g))
      ;; The page shows snapshot and restore. The divergence chart and its
      ;; mutable-vs-persistent vocabulary live only in the benchmark programs'
      ;; .md reports.
      (check-true (regexp-match? #px"Snapshot \\(µs by actor count\\)" region))
      (check-true (regexp-match? #px"Restore \\(µs by actor count\\)" region))
      (check-false (regexp-match? #px"Divergence|glowcap mutable|glowcap persistent|entries / actor" region)))
    (test-case "iroh"
      (define h (parse-transports iroh-out))
      (check-equal? (hash-ref (hash-ref h "tcp") 'p50) 43750)
      (check-equal? (hash-ref (hash-ref h "iroh") 'p50) 155209)
      (check-equal? (hash-ref (hash-ref h "iroh") 'rps) 6319)
      (check-exn exn:fail? (lambda () (parse-transports (string-append iroh-out iroh-out))))
      (define region (transport-region h))
      (check-true (regexp-match? (regexp-quote "<td>Noise over TCP</td><td>53.2 µs</td><td>252 µs</td><td>63.2 µs</td>") region))
      (hash-remove! h "noise-tcp:report")
      (check-exn exn:fail? (lambda () (transport-region h)))
      ;; latency renders in µs: 155209 ns -> 155.2 µs.
      (check-true (regexp-match? #px"155.2" region)))
    (test-case "capnp-rpc"
      (define one (parse-transports (capnp-out 10700 10000 19100)))
      (define two (parse-transports (capnp-out 14700 14200 19500)))
      (check-equal? (hash-ref (hash-ref one "capnp-cpp") 'p50) 10700)
      ;; The default codec and the greet call key by transport alone; the
      ;; other codec adds +codec and the report call adds :report.
      (check-equal? (hash-ref (hash-ref one "tcp") 'p50) 10000)
      (check-equal? (hash-ref (hash-ref one "tcp+capnp") 'p50) 10100)
      (check-equal? (hash-ref (hash-ref one "tcp:report") 'p50) 15000)
      (check-equal? (hash-ref (hash-ref one "capnp-cpp:report") 'p50) 15700)
      (define middle (rpc-medians (list two one (parse-transports (capnp-out 11000 11000 19200)))))
      (check-equal? (hash-ref (hash-ref middle "tcp") 'p50) 11000)
      (check-equal? (hash-ref (hash-ref middle "tcp") 'range) '(10000 14200))
      (check-equal? (rpc-medians (list two one middle two one)) middle)
      (check-exn exn:fail? (lambda () (rpc-medians (list one two))))
      (check-exn exn:fail? (lambda () (rpc-medians (list one two (hash)))))
      (define region (capnp-rpc-region middle (rpc-medians (list two two two))))
      (check-true (regexp-match? #px"Cap'n Proto Rust" region))
      (check-true (regexp-match? (regexp-quote "<td>glowcap, Syrup</td><td>11.0 (10.0–14.2)</td><td>14.2 (14.2–14.2)</td>") region))
      (check-true (regexp-match? (regexp-quote "<td>glowcap, Cap'n Proto codec</td><td>11.1 (10.1–14.3)</td>") region))
      (check-true (regexp-match? #px"class=\"bench-charts\"" region)))
    (test-case "glance"
      (define iroh (parse-transports (string-append iroh-out "loop transport=iroh conns=16 calls_each=1000 aggregate_rps=54365 mode=fast\n")))
      (define region (glance-region (parse-codec codec-out) (parse-frameview fv-out) (parse-peer peer-out)
                                    iroh (parse-langs-md langs-md) (parse-loam loam-out)))
      ;; One allocation reads singular, and large counts carry separators.
      (check-true (regexp-match? #px"<strong>1</strong><span>allocation per delivered message" region))
      (check-true (regexp-match? #px"<strong>54,365</strong>" region))
      (check-true (regexp-match? #px"<strong>728 B</strong>" region))
      (check-true (regexp-match? #px"href=\"#persistent-actors-in-loam\"" region)))
    (test-case "loam"
      (define rows (parse-loam loam-out))
      ;; The 256-byte footprint and the edit-unrelated-read row must not parse.
      (check-equal? rows (list (list 64 '(1500 2100) '(7700 19750) '(1586917 1709125) '(1 6827292) '(1099776 65992))))
      (define region (loam-region rows))
      (check-true (regexp-match? #px"Call latency" region))
      ;; asleep p50 renders in µs and the restart in ms.
      (check-true (regexp-match? #px"<td>7.7 / 19.8</td>" region))
      (check-true (regexp-match? #px"<td>6.8</td>" region))
      ;; Per-conversation memory at the largest population, in KiB.
      (check-true (regexp-match? #px"holds 1 KiB per conversation, against 16.8 KiB" region)))
    (test-case "markers"
      ;; Every region main splices has its marker on the page it names, and
      ;; a page carries no marker main would leave stale.
      (define own '("stamp" "glance" "codec" "peer-scaling" "sessions" "frame-view" "langs" "iroh" "loam"))
      (define compared '("stamp" "capnp-rpc" "goblins" "snapshot"))
      (for ([page (list PERF COMPARED)] [names (list own compared)])
        (define text (file->string page))
        (for ([name (in-list names)])
          (check-true (string? (splice page text name "x")) (format "~a lacks bench:~a" page name)))
        (check-equal? (length (regexp-match* #px"<!-- bench:" text)) (length names) page)))
    (test-case "capacity preflight respects the smaller host and container budget"
      (define budget (* 500000 192 1024))
      (check-not-exn (lambda () (check-capacity-memory budget #f #f)))
      (check-exn exn:fail? (lambda () (check-capacity-memory budget budget 1)))
      (check-exn exn:fail? (lambda () (check-capacity-memory (sub1 budget) (* 2 budget) 0))))
    (test-case "live sessions require complete and consistent evidence"
      (define output
        (apply string-append
          (for*/list ([transport '("tcp" "noise-tcp")] [n '(1000 10000 50000 100000 500000)])
            (format "peer_scaling phase2 transport=~a n=~a ok=true live=~a shards=32 server_rss_kb_before=100 server_rss_kb_after=200 server_rss_delta_kb=100 client_rss_kb_before=50 client_rss_kb_after=300 elapsed_ms=1000\n" transport n n))))
      (check-equal? (length (parse-live output)) 10)
      (for ([bad (list (regexp-replace "noise-tcp" output "tcp")
                       (regexp-replace "shards=32" output "shards=4")
                       (regexp-replace "client_rss_kb_after=300" output "client_rss_kb_after=10"))])
        (check-exn exn:fail? (lambda () (parse-live bad))))
      (define opens (hash "tcp:session-open" (hash 'p50 1000 'p99 3000 'mean 2000)
                          "noise-tcp:session-open" (hash 'p50 2000 'p99 4000 'mean 3000)))
      (define details
        (apply string-append
               (for*/list ([transport '("tcp" "noise-tcp")] [stage '(ready connect fetch close total)])
                 (format "session-stage transport=~a stage=~a samples=3000 warmup=300 p50_ns=1234 p99_ns=3000 mean_ns=2500\n" transport stage))))
      (define stages (parse-stages details))
      (define rendered (sessions-region (parse-live output) opens stages html-table))
      (check-true (regexp-match? #px"ready</td><td>1[.]23" rendered))
      (check-exn exn:fail? (lambda () (parse-stages (string-append details details))))
      (check-exn exn:fail? (lambda () (sessions-region (parse-live output) opens (hash) html-table)))
      (check-true (regexp-match? #px"500,000" rendered))
      (check-true (regexp-match? #px"noise-tcp" rendered))
      (check-exn exn:fail? (lambda () (sessions-region (parse-live output) (hash) stages html-table)))
      (check-exn exn:fail? (lambda () (parse-live "")))
      (check-exn exn:fail? (lambda () (parse-live (regexp-replace "live=500000" output "live=499999")))))
    (test-case "a bench waits for a quiet machine, and only so long"
      ;; Fake load and clock, so the case runs at once.
      (define (wait-on loads cpus)
        (define pauses 0)
        (define said '())
        (define left loads)
        (quiet #:cpus cpus
               #:load (lambda () (begin0 (car left) (unless (null? (cdr left)) (set! left (cdr left)))))
               #:pause (lambda (s) (set! pauses (+ pauses s)))
               #:say (lambda (line) (set! said (cons line said))))
        (list pauses (reverse said)))
      ;; Eight CPUs start under 2, and the wait says why it holds.
      (check-equal? (wait-on '(1.9) 8) '(0 ()))
      (check-equal? (wait-on '(5.0 2.0 1.5) 8)
                    '(40 ("waiting for a quiet machine: load 5, starting under 2")))
      ;; No load reading starts at once, and a small machine still starts under 1.
      (check-equal? (wait-on '(#f) 8) '(0 ()))
      (check-equal? (wait-on '(0.9) 2) '(0 ()))
      ;; A machine that stays busy refuses after the deadline instead of hanging.
      (check-exn #px"load stayed at or above 2 for 10 minutes \\(last 9.5\\)"
                 (lambda () (wait-on '(9.5) 8))))
    (test-case "benches keep to the fast cores of one cache"
      ;; Two clusters of ten, each with five fast cores and its own cache, the
      ;; shape that splits a bench's threads across caches.
      (define two-clusters
        (for/list ([c (in-range 20)])
          (list c (if (memv (modulo c 10) '(5 6 7 8 9)) 3900000 2808000) (if (< c 10) "0-9" "10-19"))))
      (check-equal? (fast-cores-sharing-a-cache two-clusters) '(5 6 7 8 9))
      ;; The cache holding the most fast cores wins over the lower-numbered one.
      (check-equal? (fast-cores-sharing-a-cache
                     '((0 3 "a") (1 3 "b") (2 3 "b") (3 1 "a")))
                    '(1 2))
      ;; One cache, or no cache information, keeps every fast core.
      (check-equal? (fast-cores-sharing-a-cache '((0 2 "0-3") (1 3 "0-3") (2 3 "0-3") (3 3 "0-3"))) '(1 2 3))
      (check-equal? (fast-cores-sharing-a-cache '((1 3 #f) (0 3 #f))) '(0 1))
      ;; Fewer than two fast cores in any cache leaves the benches unconfined.
      (check-equal? (fast-cores-sharing-a-cache '((0 3 "a") (1 3 "b") (2 1 "a"))) '())
      (check-equal? (fast-cores-sharing-a-cache '()) '()))
    (test-case "report paths come from the current command"
      (define output "reports written:\n  /work/zig-out/bench-reports/goblins-compare-123.md\n")
      (check-equal? (report-path 'goblins output) (build-path "zig-out/bench-reports" "goblins-compare-123.md"))
      (check-equal? (report-path 'langs "artifacts: zig-out/bench-reports/langs-compare-54.{txt,md,*.svg}")
                    (build-path "zig-out/bench-reports" "langs-compare-54.md"))
      (check-exn exn:fail? (lambda () (report-path 'langs output)))
      (check-exn exn:fail? (lambda () (report-path 'goblins (string-append output output)))))
    (test-case "missing or malformed rows cannot become zero bars"
      (for ([md (list "" (string-append langs-md langs-md) (regexp-replace "0.76" langs-md "..") (regexp-replace "0.76" langs-md "-1"))])
        (check-exn exn:fail? (lambda () (parse-langs-md md)))))
    (test-case "snapshot comparisons require matching populations"
      (check-exn exn:fail? (lambda () (snapshot-region (parse-snapshot snap-out)
                                                        (parse-goblins-snapshot (regexp-replace "k=64" gsnap-out "k=32"))))))
    (test-case "langs"
      (define rows (parse-langs-md langs-md))
      ;; Three data rows; the header separator (`| --- | ...`) must not parse.
      (check-equal? (length rows) 3)
      (check-equal? (car rows) (list "zig" "zig" 0.76 1262 "4.91" "144.0" 15.47))
      (check-equal? (list-ref (caddr rows) 0) "goblins-ref")
      (check-equal? (list-ref (caddr rows) 6) 394.88)
      (define region (langs-region rows))
      (check-true (regexp-match? #px"<svg" region))
      (check-true (regexp-match? #px"KiB/conn" region))
      (check-true (regexp-match? #px"Cold start" region))
      (check-true (regexp-match? #px"goblins-ref" region))
      (check-true (regexp-match? #px"Cold start includes" region)))))

(exit (if (zero? (run-tests suite)) 0 1))
