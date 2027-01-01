---
type: static
description: How to use the Operator, Listeners, Peering and Visualizer pages in Rooms Operations, and how to forget several rooms at once.
audience: human
sources:
  - resource: /apps/rooms/rust/application/src/server/operations/operator.rs
  - resource: /apps/rooms/web/ui/operations/
---

# The Operations page

The Operations page is where an operator looks after a running server from the
browser. Each of its pages opens with the
[capability](operating.md#operator-capabilities) that grants it.

## Inspect and the inventories

The **Operator** page opens with **Inspect**, which lists what the directory holds: rooms, occupants, registrations,
and durable links (whether one is active, never its swiss number), beside the
server's recent failures.

**The operator's inventories** add the capabilities the server owns, grouped
by kind, with one search across all of them.

- The directory does the matching, so counts cover everything it holds. A
  page holds at most <!-- value rust/application/src/server/operations/operator.rs MAX_PAGE -->32<!-- /value --> rows.
- Every word of a search must appear in a row, in any field and any order.
- The headings of the room, link, membership and retained reference lists open
  filters. The search and every filter apply together.
- Ticked rows are retired together, or every match when a search or a filter
  leaves more than the page has loaded. **Rooms and their links** retires
  ticked rows only. Either asks first, then works in
  batches, and the operator can stop between batches.

## Forgetting several rooms

To forget several rooms, tick them in **Rooms and their links** and select the
**Forget** button beside the count. To find the rooms that have piled up,
select the list's heading and turn off **Listed** and **With members**, then
use **Select all**. Rooms reads the list again before it asks, and says when
some of the rooms have members in them. A room that was empty when Rooms
asked stays if someone joins before it is forgotten. **Stop** ends a run after
the room it is on, and a refused room does not hold up the rest. Rooms run by
IRC bridges take no tick.

## Listeners, Peering and Visualizer

**The Listeners page** has one switch per transport the server lists, each
described in its provider's own words.

- A listener that is up shows its locator. One that is down shows a field for
  each setting it accepts when brought up.
- The listener serving this page is marked and cannot be switched off.

**The Peering page** lets you list a room from another directory in this
one, provided this tab has joined that room. This directory, and
everyone who joins, must be able to reach the room’s directory at the address
it announces. If this directory can’t, the page says so and lists nothing.
Someone already in the room who joins the listing gets the conversation they
have, because a room gives each session one place.
Each listing returns a lease
capability that can revoke it. Dropping the capability without revoking leaves
the listing in place until the directory connection ends.

**The Visualizer page** shows the endpoint this session publishes its trace to
and whether publishing is **on**, **refused**, or reconnecting. Publishing
starts when the **Live trace** toggle under **Holdings** holds the trace link,
and the page has no switch of its own.
