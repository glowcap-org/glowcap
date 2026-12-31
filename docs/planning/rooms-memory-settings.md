# Changing a Rooms service's memory limit

Status: active plan. Delete this plan when its
[roadmap item](../roadmap.md#what-starts-next) closes.

## What an operator needs

Today the directory, session, archive and IRC services accept a
[Host ceiling](../limits.md) at startup. An operator who wants to make
room for a second service should be able to lower the running Host's
limit, watch the effect and undo the change without restarting either
service.

A limit low enough to stop new calls can also stop the call that would
raise it again. Build and test recovery before offering a live control.

## How to ship it

1. Give the service operator a local way to restore the startup setting
   that works even when the Host refuses every new call. Keep the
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
