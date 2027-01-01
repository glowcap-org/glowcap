# What does a sealed session cost?

Status: active plan. Delete this plan when the opening and capacity
measurements in the [roadmap](../roadmap.md#what-starts-next) are complete.

## What this is for

Someone opening one connection per job needs to know how long it takes
to get a usable reference. Someone running a service needs to know how
many connections can stay open. A fast call on an existing connection
answers neither question.

## Where things stand

The [opening measurements](../../bench/README.md#session-opening) separate
a usable reference from teardown and account for both sides of the
handshake. Only cleartext TCP has reached 500,000 simultaneous sessions.

## Steps

1. Give each simulated client a fresh identity. Complete the Noise
   handshake and exchange a verified call on every socket. Keep duplicate
   session refusal in the server. Confirm that one failed client fails
   the barrier, then compare memory at matching counts and shard settings.
2. Run the [capacity procedure](../../bench/README.md) through 500,000
   sealed sessions on an isolated host. Publish the counts actually
   reached, both processes’ memory, elapsed time and the limiting resource
   if the run stops early. A partial run leaves this step open.

## Where the code is

Start at `openMeasure` and `serveChurn` in `bench/transport_bench.zig`.
The capacity coordinator and workers live in `bench/peer_scaling/`.
`bench/site_sessions.rkt` renders both results.
