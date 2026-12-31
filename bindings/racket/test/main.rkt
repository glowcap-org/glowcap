#lang racket/base
;; The Racket binding's test suite. Each required module is independently
;; loadable and owns one scenario family; this root preserves their execution
;; order and the single teardown boundary used by `zig build racket-test`.

;; `backpressure.rkt` comes first because it drives two Hosts from two threads
;; before any other scenario has loaded what a drain needs.
(require "scenarios/support.rkt"
         "scenarios/backpressure.rkt"
         "scenarios/diagnostics.rkt"
         "scenarios/waits.rkt"
         "scenarios/ffi-parent.rkt"
         "scenarios/host-options.rkt"
         "scenarios/actors-and-sessions.rkt"
         "scenarios/framing-and-gc.rkt"
         "scenarios/reference-ownership.rkt"
         "scenarios/refused-releases.rkt"
         "scenarios/host-actors.rkt"
         "scenarios/promises.rkt"
         "scenarios/listeners.rkt"
         "scenarios/abandoned-dial.rkt"
         "scenarios/rejected-handshake.rkt"
         "scenarios/silent-acceptor.rkt"
         "scenarios/released-owners.rkt"
         "scenarios/iroh-loop-failure.rkt"
         "scenarios/proxies.rkt"
         "scenarios/lifecycle.rkt"
         "scenarios/close-input.rkt"
         "scenarios/callbacks-and-redeem.rkt"
         "scenarios/transports.rkt"
         "scenarios/killed-callers.rkt"
         "scenarios/ended-drains.rkt"
         "scenarios/failed-loops.rkt"
         "scenarios/ended-sessions.rkt"
         "scenarios/ended-streams.rkt"
         "scenarios/failed-drains.rkt"
         "scenarios/failed-reads.rkt"
         "scenarios/memory-shortage.rkt"
         "scenarios/memory-wait.rkt"
         "scenarios/memory-floor.rkt"
         "scenarios/reported-ends.rkt"
         "scenarios/session-ends.rkt"
         "scenarios/failure-owners.rkt"
         "scenarios/unloaded-driver.rkt"
         "scenarios/behavior-turns.rkt"
         "scenarios/verb-turns.rkt"
         "scenarios/unread-close.rkt"
         "scenarios/pressure-close.rkt")

(close-test-runtimes!)
(printf "racket test OK: the onion transport reached a fake Tor and reported its service\n")
