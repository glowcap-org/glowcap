# What does a sealed session cost?

Status: active plan. Delete this plan when the opening and capacity
measurements in the [roadmap](../roadmap.md#what-starts-next) are complete.

## What this is for

Someone opening one connection per job needs to know how long it takes
to get a usable reference. Someone running a service needs to know how
many connections can stay open. A fast call on an existing connection
answers neither question.

## Where things stand

The [published measurements](https://glowcap.org/performance/#live-sessions)
time a full client lifecycle for TCP and Noise over TCP. Only the cleartext
run reaches the 500,000-session barrier. The load generator uses a smaller
peer than the server. Report their costs separately.

## The decision

Keep a run with only the original timer. Collect detailed timings on a
second run of the same workload. Time intervals on opposite ends overlap.
Adding their medians would assign some time twice.

## Steps

1. Separate connect, first successful fetch and close on each client
   sample. Check that the intervals sum to the elapsed time before
   computing percentiles. Keep warmups out of every distribution.
2. Attribute connect time to key preparation, socket setup, the wait for
   acceptance and the handshake. Use the same clock for both processes
   on loopback. Account for overlapping work and explain any total over
   twice the measured component cost. Profile before changing the driver.
3. Give each simulated client a fresh identity. Complete the Noise
   handshake and exchange a verified call on every socket. Keep duplicate
   session refusal in the server. Confirm that one failed client fails
   the barrier, then compare memory at matching counts and shard settings.
4. Run the [capacity procedure](../../bench/README.md) through 500,000
   sealed sessions on an isolated host. Publish the counts actually
   reached, both processes’ memory, elapsed time and the limiting resource
   if the run stops early. A partial run leaves this step open.

## Parallel work

The timing work owns the transport benchmark. Capacity work owns the
live workers and starts with a small barrier. Run measurements one at a
time. The timing owner integrates the report and updates the roadmap.

## Where the code is

Start at `openMeasure` and `serveChurn` in `bench/transport_bench.zig`.
The capacity coordinator and workers live in `bench/peer_scaling/`.
`bench/site_sessions.rkt` renders both results.
