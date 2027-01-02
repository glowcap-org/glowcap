# Changing a Rooms service's memory limit

Status: active plan. Delete this plan when its
[roadmap item](../roadmap.md#what-starts-next) closes.

## What an operator needs

The [session command](../limits.md) can change and restore a running
Host’s limit through the private workspace socket. The directory, archive
and IRC services still take their ceilings only at startup.

An operator who wants to make
room for a second service should be able to lower the running Host's
limit, watch the effect and undo the change without restarting either
service.

A limit low enough to stop new calls can also stop the call that would
raise it again. Build and test recovery before offering a live control.

## Who can restore a limit

Give the service operator a private local socket. A request for status
names the service and reports its startup ceiling, current limit and
allocation. Restore uses the ceiling captured at startup, even if the
container now reports a different amount of memory. It must work without
opening a session, making a network call or reading a room.

The session service already has a local control socket. Reuse its private
request handling where the caller has the same authority. A directory,
archive or IRC operator needs only that service’s memory controls. Never
require access to another service’s workspace to restore a limit.

## How to ship it

1. Extend local recovery to the directory, archive and both IRC services
   even when the Host refuses every new call. Keep the
   startup ceiling in force. If no ceiling was set, show that explicitly.
2. Expose the startup ceiling, active limit and current Host allocation
   together. Use the Host's own accounting and return its reason when
   it refuses a change. Show the limit still in effect after a refusal.
3. Give the operator control of each service independently. The CLI
   and Rooms page should use the same operation. A diagnostics link
   grants observation only.

Exercise a running deployment with two services. Lower one limit until
admission stops, restore it from outside that Host, and show that calls
resume. Check that neither a read-only link nor a request above the
ceiling changes the limit, and that the other service keeps its settings.
