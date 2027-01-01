#lang racket/base
;; Regenerate the benchmark reports on the performance pages from live runs.
;;
;;   zig build bench-site-report   (needs racket + goblins)
;;
;; Runs every bench in ReleaseFast, parses its output, renders compact
;; grouped-bar SVGs and HTML value tables, and splices each into its page
;; between `<!-- bench:<name> -->` markers, the same "tool writes into a
;; committed file" pattern as gen-header. glowcap's own costs go to
;; site/content/performance.smd and the comparisons with Cap'n Proto RPC and
;; Goblins to site/content/performance/compared.smd, both stamped with the
;; same run. site_machine.rkt decides where and when each bench runs, and
;; bench/README.md says which cores the benches keep. Surrounding
;; prose is left untouched. There is no stale-check: bench numbers vary by
;; machine, so the pages are a dated snapshot you refresh, not a gated
;; invariant.
;;
;; Parsers and renderers are pure and exercised by site_report-test.rkt; only
;; `main` runs benches and writes the file.
(require racket/string racket/list racket/format racket/system racket/port racket/file "site_chart.rkt" "site_sessions.rkt" "site_machine.rkt")

(provide report-path parse-codec parse-frameview parse-peer parse-goblins-md parse-snapshot parse-goblins-snapshot parse-iroh
         rpc-medians parse-langs-md parse-loam parse-live sessions-region
         svg-bars legend html-table thousands splice PERF COMPARED
         codec-region peer-region frameview-region goblins-region snapshot-region iroh-region langs-region loam-region
         capnp-rpc-region glance-region)

;; ── Palette (site assets/style.css) ──────────────────────────────────────────
;; Each colour is a custom property with a literal fallback. The charts are
;; emitted inline into the page, so they read the site's tokens directly and
;; follow the theme. The fallback is what the light theme resolves to anyway,
;; and it is also what renders if these are ever viewed outside the page.
(define TEAL "var(--teal, #257f88)")           ; Goblins / Syrup / Cap'n Proto C++ RPC
(define AMBER "var(--accent, #c76f18)")        ; glowcap / Cap'n Proto codec
(define GREEN "var(--dia-green, #4f8a5b)")     ; glowcap + time-travel, Cap'n Proto Rust (third series)
(define AMBER-DEEP "var(--dia-accent-deep, #a4560c)") ; glowcap under its Cap'n Proto codec, beside the AMBER Syrup bar

(define PERF "site/content/performance.smd")
(define COMPARED "site/content/performance/compared.smd")
(define REPORTS "zig-out/bench-reports")

;; ── Parsers (pure) ───────────────────────────────────────────────────────────
(define (n s) (and s (string->number s)))

;; codec: rows of (op codec frame-bytes ns/op MB/s), plus dispatch turns/s and
;; sparse-insert ns.
(define (parse-codec out)
  (define rows
    (for/list ([m (regexp-match* #px"(encode|decode) codec=(\\S+) iters=\\d+ frame_bytes=(\\d+) ns_per_op=([0-9.]+) mb_per_sec=(\\d+)"
                                 out #:match-select values)])
      (list (list-ref m 1) (list-ref m 2) (n (list-ref m 3)) (n (list-ref m 4)) (n (list-ref m 5)))))
  (define disp (regexp-match #px"dispatch turns=\\d+ ns_per_turn=[0-9.]+ turns_per_sec=(\\d+)" out))
  (define sparse (regexp-match #px"sparse_import_table inserts=\\d+ ns_per_insert=([0-9.]+)" out))
  (define sample-counts
    (for/list ([line (regexp-match* #px"(?m:^(?:encode|decode|decode-into|dispatch|sparse_import_table) [^\n]*$)" out)])
      (define samples (regexp-match #px" samples=(\\d+)$" line))
      (and samples (n (list-ref samples 1)))))
  (unless (and (pair? sample-counts)
               (andmap exact-positive-integer? sample-counts)
               (apply = sample-counts))
    (error 'parse-codec "missing or inconsistent batch sample counts"))
  (hash 'rows rows
        'samples (car sample-counts)
        'dispatch_tps (and disp (n (list-ref disp 1)))
        'sparse_ns (and sparse (n (list-ref sparse 1)))))

;; codec cell lookup: op ∈ {"encode","decode"}, codec ∈ {"syrup","capnp"}.
(define (codec-cell c op codec field) ; field ∈ 'frame 'ns 'mbps
  (define row (findf (lambda (r) (and (string=? (car r) op) (string=? (cadr r) codec))) (hash-ref c 'rows)))
  (and row (list-ref row (case field [(frame) 2] [(ns) 3] [(mbps) 4]))))

(define (parse-frameview out)
  (define fv (regexp-match #px"frame_view iterations=(\\d+) bytes=(\\d+)" out))
  (define ml (regexp-match #px"model_layout Argument=(\\d+) Message=(\\d+) Reference=(\\d+) Resolution=(\\d+)" out))
  (define wp (regexp-match #px"wire_path turns=(\\d+) total_allocs=(\\d+) per_turn=(\\d+)" out))
  (hash 'iters (and fv (n (list-ref fv 1)))
        'arg (and ml (n (list-ref ml 1))) 'msg (and ml (n (list-ref ml 2)))
        'ref (and ml (n (list-ref ml 3))) 'res (and ml (n (list-ref ml 4)))
        'turns (and wp (n (list-ref wp 1))) 'per_turn (and wp (n (list-ref wp 3)))))

;; peer-scaling: list of (scenario bytes/conn gib@500k) in printed order.
(define (parse-peer out)
  (for/list ([m (regexp-match* #px"peer_scaling scenario=(\\S+) sample=\\d+ inline_struct_bytes=\\d+ heap_per_peer_bytes=[0-9.]+ bytes_per_conn=([0-9.]+) mem_at_500k_gib=([0-9.]+)"
                               out #:match-select values)])
    (list (list-ref m 1) (n (list-ref m 2)) (n (list-ref m 3)))))

;; iroh round-trip (bench/transport_bench.zig): one `roundtrip` line per row,
;; carrying `codec=` and `call=` after the transport. The key is the
;; transport, then `+codec` for a codec other than the default Syrup, then
;; `:call` for a call other than `greet`: `tcp`, `tcp+capnp`, `tcp:report`,
;; `tcp+capnp:report`. So the plain greet rows stay addressable by transport.
;; The Cap'n Proto echo benches (bench/capnp/) print the same line without a
;; codec, with `transport=capnp-cpp` or `transport=capnp-rust`, so this parses
;; them too. Returns key -> (hash 'p50 'p99 'mean 'rps), all in the printed
;; units (latency ns, throughput round-trips/s).
(define (parse-iroh out)
  (define h (make-hash))
  (for ([m (regexp-match* #px"roundtrip transport=(\\S+)(?: codec=(\\S+))?(?: call=(\\S+))? calls=\\d+ warmup=\\d+ p50_ns=(\\d+) p99_ns=(\\d+) mean_ns=(\\d+) rps=(\\d+)"
                          out #:match-select values)])
    (define codec (list-ref m 2))
    (define call (list-ref m 3))
    (define key (string-append (list-ref m 1)
                               (if (or (not codec) (equal? codec "syrup")) "" (string-append "+" codec))
                               (if (or (not call) (equal? call "greet")) "" (string-append ":" call))))
    (hash-set! h key
               (hash 'p50 (n (list-ref m 4)) 'p99 (n (list-ref m 5))
                     'mean (n (list-ref m 6)) 'rps (n (list-ref m 7)))))
  ;; The design-point line: aggregate round-trips/s with `conns` connections
  ;; multiplexed on one event loop (ADR-0019), stored beside the per-transport
  ;; serial entries.
  (let ([lm (regexp-match #px"loop transport=iroh conns=(\\d+) calls_each=\\d+ aggregate_rps=(\\d+)" out)])
    (when lm
      (hash-set! h 'loop_conns (n (list-ref lm 1)))
      (hash-set! h 'loop_rps (n (list-ref lm 2)))))
  h)

;; goblins: parsed from the suite's generated markdown table. Returns a hash
;; suite -> (hash 'goblins (cons p50 rps) 'glowcap (cons p50 rps) 'glowcap-tt (cons p50 rps)).
;; `glowcap-tt` must precede `glowcap` in the alternation so the longer backend
;; name wins; a bare `glowcap` alternative would match its prefix and skip the row.
(define (parse-goblins-md md)
  (define h (make-hash))
  (for ([m (regexp-match* #px"\\| (\\S+) \\| (goblins|glowcap-tt|glowcap) \\| ([0-9.]+) \\| [0-9.]+ \\| [0-9.]+ \\| (\\d+) \\|"
                          md #:match-select values)])
    (define suite (list-ref m 1))
    (define cur (hash-ref h suite (lambda () (make-hash))))
    (hash-set! cur (string->symbol (list-ref m 2)) (cons (n (list-ref m 3)) (n (list-ref m 4))))
    (hash-set! h suite cur))
  h)

;; snapshot (glowcap, bench/snapshot_bench.zig): the O(objects) and flat-in-bytes
;; sweeps. Each number is a median.
(define (parse-snapshot out)
  (define by-objects
    (for/list ([m (regexp-match* #px"snapshot_by_objects k=(\\d+) m=\\d+ snapshot_ns=(\\d+) ns_per_object=[0-9.]+ restore_ns=(\\d+)"
                                 out #:match-select values)])
      (list (n (list-ref m 1)) (n (list-ref m 2)) (n (list-ref m 3)))))
  (define by-bytes
    (for/list ([m (regexp-match* #px"snapshot_by_bytes k=\\d+ m=(\\d+) snapshot_ns=(\\d+) ns_per_object=[0-9.]+"
                                 out #:match-select values)])
      (list (n (list-ref m 1)) (n (list-ref m 2)))))
  (hash 'by_objects by-objects
        'by_bytes by-bytes))

;; snapshot (Goblins, bench/goblins/snapshot.rkt): the same sweeps over
;; snapshot-whactormap; ns/object is an integer there.
(define (parse-goblins-snapshot out)
  (define by-objects
    (for/list ([m (regexp-match* #px"goblins_snapshot_by_objects k=(\\d+) m=\\d+ snapshot_ns=(\\d+) ns_per_object=\\d+ restore_ns=(\\d+)"
                                 out #:match-select values)])
      (list (n (list-ref m 1)) (n (list-ref m 2)) (n (list-ref m 3)))))
  (define by-bytes
    (for/list ([m (regexp-match* #px"goblins_snapshot_by_bytes k=\\d+ m=(\\d+) snapshot_ns=(\\d+) ns_per_object=\\d+"
                                 out #:match-select values)])
      (list (n (list-ref m 1)) (n (list-ref m 2)))))
  (hash 'by_objects by-objects 'by_bytes by-bytes))

;; loam (`bench-loam -- --ordinary-only`): one row per conversation count for
;; the 4,096-byte message graph, as (conversations hot cold edit restart
;; footprint). hot/cold/edit are (p50 p99) ns, restart is (reads ns), and
;; footprint is (record_bytes cold_zig_heap_bytes).
(define LOAM-MESSAGE-BYTES "4096")
(define (parse-loam out)
  (define (by-count rx sel)
    (for/hash ([m (regexp-match* (pregexp rx) out #:match-select values)])
      (values (n (list-ref m 1)) (sel m))))
  (define (latency phase)
    (by-count (string-append "(?m:^" phase " conversations=(\\d+) message_bytes=" LOAM-MESSAGE-BYTES " .* p50_ns=(\\d+) p99_ns=(\\d+)$)")
              (lambda (m) (list (n (list-ref m 2)) (n (list-ref m 3))))))
  (define hot (latency "hot"))
  (define cold (latency "cold"))
  (define edit (latency "edit"))
  (define restart
    (by-count (string-append "restart conversations=(\\d+) message_bytes=" LOAM-MESSAGE-BYTES " reads=(\\d+) elapsed_ns=(\\d+)")
              (lambda (m) (list (n (list-ref m 2)) (n (list-ref m 3))))))
  (define footprint
    (by-count (string-append "footprint conversations=(\\d+) message_bytes=" LOAM-MESSAGE-BYTES " objects=\\d+ record_bytes=(\\d+) cold_zig_heap_bytes=(\\d+)")
              (lambda (m) (list (n (list-ref m 2)) (n (list-ref m 3))))))
  (for/list ([c (in-list (sort (hash-keys restart) <))])
    (list c (hash-ref hot c) (hash-ref cold c) (hash-ref edit c) (hash-ref restart c) (hash-ref footprint c))))

;; langs (per-language consumer cost): parsed from the langs bench's generated
;; markdown table. Returns an ordered list of (client runtime p50 rps setup mem
;; cold) rows, in roster order. The header separator row never matches because
;; the client column must begin with a letter, not a dash.
(define (parse-langs-md md)
  (define rows
    (for/list ([line (in-lines (open-input-string md))]
               #:when (regexp-match? #px"^\\| [a-z][\\w-]* \\|" line)
               #:unless (string-prefix? line "| client |"))
      (define cells (map string-trim (string-split line "|" #:trim? #t)))
      (unless (and (>= (length cells) 10)
                   (regexp-match? #px"^[a-zA-Z0-9./_+-]+$" (cadr cells))
                   (regexp-match? #px"^\\d+$" (list-ref cells 6))
                   (for/and ([index (in-range 2 10)])
                     (define value (list-ref cells index))
                     (if (= index 8)
                         (regexp-match? #px"^(?:-|-?\\d+(?:\\.\\d+)?)$" value)
                         (regexp-match? #px"^\\d+(?:\\.\\d+)?$" value))))
        (error 'site-report "invalid language measurement: ~a" line))
      (list (car cells) (cadr cells) (n (list-ref cells 2)) (n (list-ref cells 6))
            (list-ref cells 7) (list-ref cells 8) (n (list-ref cells 9)))))
  (when (or (null? rows) (check-duplicates (map car rows)))
    (error 'site-report "missing or duplicate language measurements"))
  rows)

;; ── Rendering (pure) ─────────────────────────────────────────────────────────
;; Numbers and bar charts come from site_chart.rkt.
(define (legend . pairs) ; pairs: (list name color) ...
  (string-append
   "<div class=\"bench-legend\">"
   (apply string-append (for/list ([pr (in-list pairs)]) (format "<span><i style=\"background:~a\"></i>~a</span>" (cadr pr) (car pr))))
   "</div>"))

(define (html-table headers rows)
  (string-append
   "<table>\n<thead><tr>" (apply string-append (map (lambda (h) (format "<th>~a</th>" h)) headers)) "</tr></thead>\n<tbody>\n"
   (apply string-append
          (for/list ([row (in-list rows)])
            (string-append "<tr>" (apply string-append (map (lambda (c) (format "<td>~a</td>" c)) row)) "</tr>\n")))
   "</tbody></table>"))

;; The chart is role="img", and an image role with no accessible name is
;; announced as nothing, so the figure lends its caption to the svg as the
;; aria-label. Captions here are plain sentences with no attribute-breaking
;; characters.
(define (figure caption svg #:legend [pairs #f])
  (string-append "<figure>\n<figcaption><strong>" caption "</strong></figcaption>\n"
                 (if pairs (string-append (apply legend pairs) "\n") "")
                 (string-replace svg "role=\"img\">"
                                 (string-append "role=\"img\" aria-label=\"" caption "\">"))
                 "\n</figure>"))
(define (charts . figs) (string-append "<div class=\"bench-charts\">\n" (string-join figs "\n") "\n</div>"))

;; One chart beside what reads with it, a table or a note, so a lone figure
;; does not sit in the middle of an empty row. They stack on a narrow screen.
(define (panel fig beside)
  (string-append "<div class=\"bench-panel\">\n" fig "\n<div>\n" beside "\n</div>\n</div>"))

;; The page's opening row: one figure per card, each linking to the section
;; that measures it. Every figure is glowcap's own, so the comparisons stay
;; with the charts that draw them.
(define (glance-card anchor value label)
  (format "<a class=\"card bench-glance-card\" href=\"#~a\"><strong>~a</strong><span>~a</span></a>" anchor value label))

(define (glance-region codec fv peer iroh langs loam)
  (define idle (findf (lambda (row) (string=? (car row) "idle")) peer))
  (define zig (findf (lambda (row) (string=? (car row) "zig")) langs))
  (define big (last loam))
  (define per-turn (hash-ref fv 'per_turn))
  (string-append
   "<div class=\"bench-glance\">\n"
   (string-join
    (list
     (glance-card "frame-ownership-and-dispatch" per-turn
                  (format "allocation~a per delivered message" (if (= per-turn 1) "" "s")))
     (glance-card "codec-throughput" (format "~aM" (~r (/ (hash-ref codec 'dispatch_tps) 1e6) #:precision 1))
                  "messages a second through the protocol engine, without sockets")
     (glance-card "per-connection-footprint" (format "~a B" (commas (cadr idle)))
                  "of protocol state for each idle connection")
     (glance-card "encrypted-transport-round-trip" (commas (hash-ref iroh 'loop_rps))
                  (format "encrypted round trips a second over ~a iroh connections on one server loop" (hash-ref iroh 'loop_conns)))
     (glance-card "cost-through-each-language-binding" (format "~a ms" (r1 (list-ref zig 6)))
                  "from starting the Zig client to its first finished task")
     (glance-card "persistent-actors-in-loam" (format "~a µs" (r1 (/ (car (list-ref big 2)) 1000.0)))
                  (format "median time to reload a recent actor header with ~a conversations in LMDB" (commas (car big)))))
    "\n")
   "\n</div>"))

;; ── Per-bench regions (body inside the =html block) ──────────────────────────
(define (codec-region c)
  (define (cell op cd f) (codec-cell c op cd f))
  (define svg (svg-bars '("encode" "decode")
                        (list (list "Syrup" TEAL (list (cell "encode" "syrup" 'ns) (cell "decode" "syrup" 'ns)))
                              (list "Cap'n Proto" AMBER (list (cell "encode" "capnp" 'ns) (cell "decode" "capnp" 'ns))))
                        (lambda (v) (~r v #:precision 0))))
  (define (row label op f fmt) (list label (fmt (cell op "syrup" f)) (fmt (cell op "capnp" f))))
  (string-append
   (panel
    (figure "Nanoseconds per message, lower is better." svg
            #:legend (list (list "Syrup" TEAL) (list "Cap'n Proto" AMBER)))
    (html-table '("" "Syrup" "Cap'n Proto")
                (list (row "encode ns" "encode" 'ns r1)
                      (row "decode ns" "decode" 'ns r1)
                      (row "encode MB/s" "encode" 'mbps commas)
                      (row "decode MB/s" "decode" 'mbps commas)
                      (row "frame bytes" "encode" 'frame commas))))
   (format "\n<p class=\"bench-note\">Timings use the median of ~a batches per case. The protocol engine alone, with no sockets, handles ~a inbound messages a second, and adds an entry to a sparse import table in ~a ns.</p>"
           (hash-ref c 'samples) (commas (hash-ref c 'dispatch_tps)) (r1 (hash-ref c 'sparse_ns)))))

(define (peer-region rows)
  (define svg (svg-bars (map car rows)
                        (list (list "bytes / connection" TEAL (map cadr rows)))
                        commas))
  (panel
   (figure "Bytes of protocol state per connection, including heap memory." svg)
   (html-table '("connection state" "bytes / connection" "at 500k connections")
               (for/list ([row (in-list rows)])
                 (list (car row) (commas (cadr row)) (format "~a GiB" (~r (caddr row) #:precision 2)))))))

;; iroh vs TCP round-trip: latency (p50/p99 µs) and throughput (round-trips/s),
;; the encrypted QUIC path beside the cleartext TCP baseline on one machine.
(define (iroh-region h)
  (define (g t k) (hash-ref (hash-ref h t) k))
  (define (us ns) (/ ns 1000.0))
  (define loop-rps (hash-ref h 'loop_rps #f))
  (define loop-conns (hash-ref h 'loop_conns #f))
  (define lat (svg-bars '("p50" "p99")
                        (list (list "TCP" TEAL (list (us (g "tcp" 'p50)) (us (g "tcp" 'p99))))
                              (list "iroh" AMBER (list (us (g "iroh" 'p50)) (us (g "iroh" 'p99)))))
                        (lambda (v) (~r v #:precision 1))))
  (define tput (svg-bars '("round-trips / s")
                         (list (list "TCP" TEAL (list (g "tcp" 'rps)))
                               (list "iroh" AMBER (list (g "iroh" 'rps))))
                         commas))
  ;; iroh against itself: the single-stream serial reciprocal vs the aggregate
  ;; throughput when one readiness loop multiplexes many connections (its design
  ;; point). Not a TCP comparison (the loop is iroh's serving model; the bars are
  ;; both iroh), so the serial number reads as latency-bound, not a ceiling.
  (define loop-fig
    (and loop-rps
         (figure
          (format "iroh round trips per second across one or ~a connections." loop-conns)
          (svg-bars (list "one stream" (format "~a connections" loop-conns))
                    (list (list "iroh" AMBER (list (g "iroh" 'rps) loop-rps)))
                    commas))))
  (define table
    (html-table '("transport" "p50 µs" "p99 µs" "round trips / s")
                (append
                 (list (list "TCP (cleartext)" (r1 (us (g "tcp" 'p50))) (r1 (us (g "tcp" 'p99))) (commas (g "tcp" 'rps)))
                       (list "iroh, one stream" (r1 (us (g "iroh" 'p50))) (r1 (us (g "iroh" 'p99))) (commas (g "iroh" 'rps))))
                 (if loop-rps
                     (list (list (format "iroh, ~a connections" loop-conns) "—" "—" (commas loop-rps)))
                     '()))))
  (string-append
   (legend (list "TCP (cleartext baseline)" TEAL) (list "iroh (encrypted QUIC)" AMBER))
   (charts
    (figure "Round-trip latency (µs, lower is better)." lat)
    (figure "Throughput (round trips a second, higher is better)." tput))
   (if loop-fig
       (panel loop-fig
              (format "<p class=\"bench-note\">On one stream the client waits for each reply before sending the next call. One server loop handles ~a clients in parallel. The clients and iroh runtime use additional threads.</p>" loop-conns))
       "")
   table))

;; Keep the whole middle run for each call, so its p99 and rate still
;; describe the same sample as its median.
(define (rpc-medians runs)
  (for/hash ([key (in-hash-keys (car runs))])
    (define ordered (sort (for/list ([h runs]) (hash-ref h key))
                          < #:key (lambda (row) (hash-ref row 'p50))))
    (values key (hash-set (cadr ordered) 'range
                          (list (hash-ref (car ordered) 'p50) (hash-ref (last ordered) 'p50))))))

;; glowcap's `tcp` calls, under its Syrup codec and under its Cap'n Proto
;; codec, beside the same calls in the Cap'n Proto C++ reference library and
;; the Rust crate: `greet`, the smallest call, and `report`, one application
;; batch. one-core and two-core are parse-iroh hashes from runs pinned both
;; threads to one core, then each thread to its own core.
(define (capnp-rpc-region one-core two-core)
  (define (us h t) (/ (hash-ref (hash-ref h t) 'p50) 1000.0))
  ;; A fixed tenth, so 10.0 does not print as 10 beside 10.7.
  (define (tenth v) (~r v #:precision '(= 1)))
  (define impls (list (list "Cap'n Proto C++" "capnp-cpp" TEAL)
                      (list "glowcap, Syrup" "tcp" AMBER)
                      (list "glowcap, Cap'n Proto codec" "tcp+capnp" AMBER-DEEP)
                      (list "Cap'n Proto Rust" "capnp-rust" GREEN)))
  (define (key i call) (if (equal? call "greet") (cadr i) (string-append (cadr i) ":" call)))
  (define (bars call)
    (svg-bars '("one core" "one core each")
              (for/list ([i (in-list impls)])
                (list (car i) (caddr i) (list (us one-core (key i call)) (us two-core (key i call)))))
              tenth))
  (define (cell h i call)
    (define k (key i call))
    (define span (hash-ref (hash-ref h k) 'range))
    (format "~a µs (~a–~a)" (tenth (us h k))
            (tenth (/ (car span) 1000.0)) (tenth (/ (cadr span) 1000.0))))
  (define (legend* impls) (apply legend (for/list ([i (in-list impls)]) (list (car i) (caddr i)))))
  (string-append
   (legend* impls)
   (charts
    (figure "Median round trip for greet (µs)." (bars "greet"))
    (figure "Median round trip for report (µs)." (bars "report")))
   (html-table '("" "greet, one core" "greet, one core each" "report, one core" "report, one core each")
               (for/list ([i (in-list impls)])
                 (list (car i) (cell one-core i "greet") (cell two-core i "greet") (cell one-core i "report") (cell two-core i "report"))))))

(define (frameview-region fv)
  (html-table '("metric" "value")
              (list (list "Allocations per delivered message" (hash-ref fv 'per_turn))
                    (list "Frames read through FrameView" (commas (hash-ref fv 'iters)))
                    (list "Argument / Message struct bytes" (format "~a / ~a" (hash-ref fv 'arg) (hash-ref fv 'msg)))
                    (list "Reference / Resolution struct bytes" (format "~a / ~a" (hash-ref fv 'ref) (hash-ref fv 'res))))))

(define (goblins-region g)
  (define suites '("echo" "registry" "mint" "taskboard"))
  (define (val suite backend sel) (sel (hash-ref (hash-ref g suite) backend)))
  ;; Three series: Goblins, the glowcap binding, and the glowcap binding with
  ;; time-travel on for every actor (GREEN), measured the same way over the wire.
  (define lat (svg-bars suites
                        (list (list "Goblins" TEAL (for/list ([s suites]) (val s 'goblins car)))
                              (list "glowcap" AMBER (for/list ([s suites]) (val s 'glowcap car)))
                              (list "glowcap + time-travel" GREEN (for/list ([s suites]) (val s 'glowcap-tt car))))
                        (lambda (v) (~r v #:precision 2))))
  (define tput (svg-bars suites
                         (list (list "Goblins" TEAL (for/list ([s suites]) (val s 'goblins cdr)))
                               (list "glowcap" AMBER (for/list ([s suites]) (val s 'glowcap cdr)))
                               (list "glowcap + time-travel" GREEN (for/list ([s suites]) (val s 'glowcap-tt cdr))))
                         thousands))
  (string-append
   (legend (list "Goblins" TEAL) (list "glowcap binding" AMBER) (list "glowcap binding + time-travel" GREEN))
   (charts (figure "Median time per workflow (ms)." lat)
           (figure "Completed workflows per second." tput))
   (html-table '("suite" "Goblins p50 (ms)" "glowcap p50 (ms)" "glowcap with snapshots p50 (ms)"
                 "Goblins workflows/s" "glowcap workflows/s" "glowcap with snapshots workflows/s")
               (for/list ([s suites])
                 (list s (~r (val s 'goblins car) #:precision 2) (~r (val s 'glowcap car) #:precision 2)
                       (~r (val s 'glowcap-tt car) #:precision 2)
                       (commas (val s 'goblins cdr)) (commas (val s 'glowcap cdr))
                       (commas (val s 'glowcap-tt cdr)))))))

;; snapshot / restore comparison. p = glowcap hash, g = goblins hash. Rows align
;; by index across both. Snapshot and restore are shown in microseconds by actor
;; count. Measured in each runtime (glowcap in Zig, Goblins in Racket), so absolute times are
;; not directly comparable.
(define (snapshot-region p g)
  (define (us ns) (/ ns 1000.0))
  (define p-obj (hash-ref p 'by_objects))
  (define g-obj (hash-ref g 'by_objects))
  (unless (and (pair? p-obj) (equal? (map car p-obj) (map car g-obj)))
    (error 'site-report "snapshot actor counts differ or are missing"))
  (define p-bytes (hash-ref p 'by_bytes))
  (define snap-svg
    (svg-bars (for/list ([row (in-list p-obj)]) (number->string (car row)))
              (list (list "Goblins" TEAL (for/list ([row (in-list g-obj)]) (us (cadr row))))
                    (list "glowcap" AMBER (for/list ([row (in-list p-obj)]) (us (cadr row)))))
              (lambda (v) (~r v #:precision 1))))
  (define restore-svg
    (svg-bars (for/list ([row (in-list p-obj)]) (number->string (car row)))
              (list (list "Goblins" TEAL (for/list ([row (in-list g-obj)]) (us (caddr row))))
                    (list "glowcap" AMBER (for/list ([row (in-list p-obj)]) (us (caddr row)))))
              (lambda (v) (~r v #:precision 1))))
  (define small (first p-bytes))
  (define big (last p-bytes))
  (string-append
   (legend (list "Goblins" TEAL) (list "glowcap" AMBER))
   (charts (figure "Snapshot (µs by actor count)." snap-svg)
           (figure "Restore (µs by actor count)." restore-svg))
   (html-table '("actors" "glowcap snapshot µs" "Goblins snapshot µs" "glowcap restore µs" "Goblins restore µs")
               (for/list ([pr (in-list p-obj)] [gr (in-list g-obj)])
                 (list (car pr) (r1 (us (cadr pr))) (r1 (us (cadr gr))) (r1 (us (caddr pr))) (r1 (us (caddr gr))))))
   (format "\n<p class=\"bench-note\">With the actor count fixed, glowcap took ~a µs to save a snapshot with ~a bytes per actor and ~a µs with ~a bytes per actor. Both runtimes share the saved state. During restore, glowcap frees discarded copies immediately. Goblins leaves that work to its garbage collector.</p>"
           (r1 (us (cadr small))) (car small)
           (r1 (us (cadr big))) (car big))))

;; Loam: call latency awake and asleep, and what memory holds, by graph size,
;; then every figure in one table.
(define (loam-region rows)
  (define (us ns) (/ ns 1000.0))
  (define (mib b) (/ b 1048576.0))
  (define groups (for/list ([r (in-list rows)]) (commas (car r))))
  (define big (last rows))
  (define (col sel) (for/list ([r (in-list rows)]) (sel r)))
  (define latency-svg
    (svg-bars groups
              (list (list "awake" AMBER (col (lambda (r) (us (car (list-ref r 1))))))
                    (list "asleep" GREEN (col (lambda (r) (us (car (list-ref r 2)))))))
              (lambda (v) (~r v #:precision 1))))
  (define memory-svg
    (svg-bars groups
              (list (list "records on disk" TEAL (col (lambda (r) (mib (car (list-ref r 5))))))
                    (list "Zig heap" AMBER (col (lambda (r) (mib (cadr (list-ref r 5)))))))
              (lambda (v) (~r v #:precision 1))))
  (string-append
   (charts (figure "Call latency (p50 µs by conversation count)." latency-svg
                   #:legend (list (list "awake" AMBER) (list "asleep" GREEN)))
           (figure "Memory (MiB by conversation count, all actors asleep)." memory-svg
                   #:legend (list (list "records on disk" TEAL) (list "Zig heap" AMBER))))
   (html-table '("conversations" "awake call p50 µs" "asleep call p50 / p99 µs" "edit p50 / p99 ms" "restart to first call ms" "records read at restart")
               (for/list ([r (in-list rows)])
                 (define cold (list-ref r 2))
                 (define edit (list-ref r 3))
                 (define restart (list-ref r 4))
                 (list (commas (car r)) (r1 (us (car (list-ref r 1))))
                       (format "~a / ~a" (r1 (us (car cold))) (r1 (us (cadr cold))))
                       (format "~a / ~a" (r1 (/ (car edit) 1e6)) (r1 (/ (cadr edit) 1e6)))
                       (r1 (/ (cadr restart) 1e6)) (car restart))))
   (format "\n<p class=\"bench-note\">At ~a conversations the Zig heap holds ~a KiB per conversation, against ~a KiB of records on disk. The heap figure excludes database pages cached by the operating system.</p>"
           (commas (car big)) (r1 (/ (cadr (list-ref big 5)) 1024.0 (car big))) (r1 (/ (car (list-ref big 5)) 1024.0 (car big))))))

;; Per-language consumer cost: one bar per client for latency p50, throughput,
;; and cold start, plus the full value table. The Goblins reference row keeps the
;; substrate bench's teal; the language rows take amber so a reader does not read
;; the reference as just another language.
(define (langs-region rows)
  (define clients (map car rows))
  (define bar-colors (map (lambda (c) (if (string=? c "goblins-ref") TEAL AMBER)) clients))
  (define (series sel) (list (list "value" AMBER (map sel rows))))
  (define p50-svg (svg-bars clients (series (lambda (r) (list-ref r 2))) (lambda (v) (~r v #:precision 2)) #:bar-colors bar-colors))
  (define rps-svg (svg-bars clients (series (lambda (r) (list-ref r 3))) commas #:bar-colors bar-colors))
  (define cold-svg (svg-bars clients (series (lambda (r) (list-ref r 6))) (lambda (v) (~r v #:precision 1)) #:bar-colors bar-colors))
  (string-append
   (legend (list "language client" AMBER) (list "Goblins reference (CapTP peer)" TEAL))
   (charts (figure "Median time per task (ms)." p50-svg)
           (figure "Tasks completed per second." rps-svg))
   (panel (figure "Cold start through the first completed task (ms)." cold-svg)
          "<p class=\"bench-note\">Cold start includes process launch, runtime loading and the first task on a running Zig server. Each bar shows the median of 21 launches. Timing stops when the client reports the verified result, before shutdown. The Goblins client uses its own implementation of CapTP.</p>")
   (html-table '("client" "runtime" "median ms/task" "tasks/s" "setup (ms/conn)" "mem (KiB/conn)" "cold (ms)")
               (for/list ([r (in-list rows)])
                 (list (car r) (list-ref r 1)
                       (~r (list-ref r 2) #:precision 2) (commas (list-ref r 3))
                       (list-ref r 4) (list-ref r 5) (~r (list-ref r 6) #:precision 1))))))

;; ── Run + splice (effectful) ─────────────────────────────────────────────────
(define (sh1 cmd)
  (string-trim
   (with-output-to-string
     (lambda () (unless (system cmd) (error 'site-report "could not read metadata: ~a" cmd))))))

;; Use only the artifact announced by this invocation. A newer-looking
;; filename may belong to an earlier run on a clock that has since changed.
(define (report-path kind output)
  (define suffix
    (case kind
      [(goblins) #px"/goblins-compare-(\\d+)\\.md\\s*$"]
      [(langs) #px"/langs-compare-(\\d+)\\.\\{txt,md,\\*\\.svg\\}\\s*$"]))
  (define stamps
    (for/list ([line (in-lines (open-input-string output))]
               #:do [(define match (regexp-match suffix line))]
               #:when match)
      (cadr match)))
  (unless (= (length stamps) 1)
    (error 'site-report "expected one ~a report from this run, got ~a" kind (length stamps)))
  (build-path REPORTS (format "~a-compare-~a.md" kind (car stamps))))

;; The commit the benches measured, marked dirty only when a file other than
;; the pages this report writes differs from it, so a second run in a clean
;; checkout does not count the first run's figures as changed source.
(define (source-stamp)
  (define commit (sh1 "git rev-parse HEAD"))
  (define changed (sh1 (format "git status --porcelain --untracked-files=no -- . ':!~a' ':!~a'" PERF COMPARED)))
  (cons commit (if (string=? changed "") "" "-dirty")))

(define (stamp-region source)
  (define mem-kb (n (cadr (regexp-match #px"MemTotal:\\s+(\\d+)" (file->string "/proc/meminfo")))))
  (define gib (~r (/ mem-kb 1048576.0) #:precision 0))
  (define goblins-v
    (let ([m (regexp-match #px"GOBLINS_VERSION=\"([^\"]+)\"" (file->string ".devcontainer/pins.sh"))])
      (if m (list-ref m 1) "unknown")))
  (define racket-v
    (let ([m (regexp-match #px"v([0-9.]+) \\[(\\w+)\\]" (sh1 "racket --version"))])
      (if m (format "Racket v~a ~a" (list-ref m 1) (string-upcase (list-ref m 2))) "Racket")))
  (format "<p class=\"bench-stamp\">Measured <a href=\"https://github.com/glowcap-org/glowcap/commit/~a\"><code>~a</code></a> on ~a. ~a, ~a logical CPUs, ~a GiB RAM, ~a, Spritely Goblins v~a and Zig ~a (ReleaseFast).</p>"
          (car source) (string-append (substring (car source) 0 9) (cdr source))
          (sh1 "date +%Y-%m-%d") (sh1 "uname -sm") (sh1 "nproc") gib
          racket-v goblins-v (sh1 "zig version")))

;; Replace the body of the `=html` block tagged with the bench marker in
;; `text`, read from `file`, which only the error names.
(define (splice file text name body)
  (define pat (pregexp (string-append "(?s:```=html\n<!-- bench:" name " GENERATED[^\n]*-->.*?```)")))
  (define repl (string-append "```=html\n<!-- bench:" name " GENERATED by `zig build bench-site-report`; edits are overwritten -->\n" body "\n```"))
  (unless (regexp-match? pat text) (error 'site-report "marker not found in ~a: bench:~a" file name))
  (regexp-replace pat text (lambda _ repl)))

;; Splice every (name . body) region into `file` and write it back.
(define (splice-file file regions)
  (define out
    (for/fold ([t (file->string file)]) ([pair (in-list regions)])
      (splice file t (car pair) (cdr pair))))
  (call-with-output-file file (lambda (o) (display out o)) #:exists 'replace))

(module+ main
  ;; Every tool a bench needs, checked before the first bench, so a missing one
  ;; fails in a second instead of after twenty minutes of runs. A container
  ;; older than the Dockerfile is the usual cause, and rebuilding it is the fix.
  (for ([tool '("cargo" "capnp" "g++" "pkg-config" "python3" "unshare" "ip" "taskset")])
    (unless (find-executable-path tool)
      (error 'site-report "~a is not on PATH; rebuild the devcontainer (.devcontainer/bin/up.sh --rebuild)" tool)))
  (unless (system "pkg-config --exists capnp-rpc")
    (error 'site-report "the capnp-rpc library is missing; rebuild the devcontainer (.devcontainer/bin/up.sh --rebuild)"))
  (unless (system "unshare -Urn sh -eu -c 'ulimit -n 524288; ip link set lo up'")
    (error 'site-report "live-session reporting needs an isolated network namespace and descriptor limit 524288"))
  (define source (source-stamp))
  (printf "running benches in ReleaseFast (this takes a few minutes)...\n") (flush-output)
  ;; Goblins first: fail fast on the CapTP step before burning ReleaseFast
  ;; minutes on the Zig benches.
  ;; Child builds do not inherit the report step's optimize mode. Name it on
  ;; every Zig command, including those that install the binding's archives.
  (define goblins-run (run "zig build bench-goblins -Doptimize=fast 2>&1"))
  (define goblins (parse-goblins-md (file->string (report-path 'goblins goblins-run))))
  (define codec (parse-codec (run "zig build bench-codec -Doptimize=fast 2>&1")))
  (define fv (parse-frameview (run "zig build bench-frame-view -Doptimize=fast 2>&1")))
  (define peer (parse-peer (run "zig build bench-peer-scaling -Doptimize=fast 2>&1")))
  ;; Thirty-two serving shards and a load process are sized for every core.
  (define live (parse-live (run-command "python3 tools/run-with-timeout.py --kill-after 5s --heartbeat 30s 10m unshare -Urn sh -eu -c 'ulimit -n 524288; ip link set lo up; exec zig build bench-peer-scaling -Doptimize=fast -- --live --live-max=500000' 2>&1")))
  (define cores (fast-cores))
  (define each-core (format "~a,~a" (car cores) (cadr cores)))
  (define opens (parse-iroh (string-append
    (run (format "zig build bench-transports -Doptimize=fast -- --transport=tcp --row=session-open --pin=~a 2>&1" each-core))
    (run (format "zig build bench-transports -Doptimize=fast -- --transport=noise-tcp --row=session-open --pin=~a 2>&1" each-core)))))
  (define snap-p (parse-snapshot (run "zig build bench-snapshot -Doptimize=fast 2>&1")))
  (define snap-g (parse-goblins-snapshot (run "racket bench/goblins/snapshot.rkt 2>&1")))
  (define (tcp-pinned row pin)
    (run (format "zig build bench-transports -Doptimize=fast -- --transport=tcp --row=~a --pin=~a 2>&1" row pin)))
  ;; Rotate the three build commands through each position. The reference
  ;; command runs C++ and Rust together. Each glowcap codec runs both calls.
  (define (rpc-runs pin)
    (define (glowcap codec)
      (string-append (tcp-pinned (string-append "greet" codec) pin)
                     (tcp-pinned (string-append "report" codec) pin)))
    (define groups
      (list (lambda () (run (format "zig build bench-capnp -Doptimize=fast -- --pin=~a 2>&1" pin)))
            (lambda () (glowcap ""))
            (lambda () (glowcap " --codec=capnp"))))
    (rpc-medians
     (for/list ([i (in-range (length groups))])
       (parse-iroh (apply string-append
                          (for/list ([measure (append (drop groups i) (take groups i))])
                            (measure)))))))
  (define one-core (rpc-runs (format "~a,~a" (car cores) (car cores))))
  (define two-core (rpc-runs each-core))
  ;; Reuse the same TCP greet sample in both reports.
  (define iroh (parse-iroh (string-append
    (run "zig build bench-transports -Doptimize=fast -- --transport=iroh --row=greet 2>&1")
    (run "zig build bench-transports -Doptimize=fast -- --transport=iroh-loop 2>&1"))))
  (hash-set! iroh "tcp" (hash-ref two-core "tcp"))
  (define loam (parse-loam (run "zig build bench-loam -Doptimize=fast -- --ordinary-only 2>&1")))
  (define langs-run (run (format "zig build bench-langs -Doptimize=fast -- --require-all --pin=~a 2>&1" each-core)))
  (define langs (parse-langs-md (file->string (report-path 'langs langs-run))))
  (printf "rendering + splicing into ~a and ~a...\n" PERF COMPARED) (flush-output)
  (unless (equal? source (source-stamp))
    (error 'site-report "source changed while benchmarks ran"))
  (define stamp (stamp-region source))
  (splice-file PERF (list (cons "stamp" stamp)
                          (cons "glance" (glance-region codec fv peer iroh langs loam))
                          (cons "codec" (codec-region codec))
                          (cons "peer-scaling" (peer-region peer))
                          (cons "sessions" (sessions-region live opens html-table))
                          (cons "frame-view" (frameview-region fv))
                          (cons "langs" (langs-region langs))
                          (cons "iroh" (iroh-region iroh))
                          (cons "loam" (loam-region loam))))
  (splice-file COMPARED (list (cons "stamp" stamp)
                              (cons "capnp-rpc" (capnp-rpc-region one-core two-core))
                              (cons "goblins" (goblins-region goblins))
                              (cons "snapshot" (snapshot-region snap-p snap-g))))
  (printf "done. validate with: zig build site\n"))
