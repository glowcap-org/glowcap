---
type: static
description: Who owns what in the Rooms managed session across Loam, Rust, and React, and how it starts and recovers.
sources:
  - resource: /apps/rooms/rust/application/src/content/session/
  - resource: /apps/rooms/rust/runtime/src/session/
  - resource: /apps/rooms/rust/browser/src/
  - resource: /apps/rooms/rust/platform/src/storage/session.rs
---

# Rooms session ownership and recovery

A Rooms session is what a person keeps across devices: their identity, rooms,
direct conversations, drafts and history settings. The same Rust code runs it
in a server process and in a browser tab.

Loam stores the session's content, the capabilities it holds, its access
grants and the receipts for its changes. Rust owns session behavior. React
shows the results and submits the reader's actions.

The [shipped inventory](../../apps/rooms/shipped.md) describes product behavior.
The [roadmap](../roadmap.md) tracks room, directory and archive authority
work beyond the session.

## Owners and consumers

Paths in this table are relative to `apps/rooms/`.

| Surface | Owner | Contract |
| --- | --- | --- |
| Declarations | `rust/application/src/content/session/` | Workspace, held-storage and effect codecs. Permission requirements, presets and generated browser metadata. |
| Runtime | `rust/runtime/src/session/managed/` | Source admission, atomic storage acquisition and receipts, supervised workers and bounded readers. |
| Process | `rust/platform/src/storage/session.rs`, `rust/services/src/session/`, `rust/product/src/bin/rooms-session/` | SQLite bootstrap, stable independent use/control publications and typed local-control operations. |
| Browser | `rust/browser/src/session/managed/`, `rust/browser/src/storage/` | Per-workspace IndexedDB bootstrap, exact saved fields and retained Wasm handles. |
| Clients | `rust/glowcap/src/client/workspace/`, `rust/glowcap/src/client/access/` | Local and remote workspace calls, retained requests and independent management. |
| Page | `web/ui/session/`, `web/ui/app/start/` | Projection of requests and activity, drafts, navigation, history, files and explicit recovery. |
| Access editor | `web/ui/settings/` | Separately held controls, permission groups, revision-checked changes and descriptive inventory. |

The [effect contract](session-effects.md) covers how a change is admitted,
sent and settled. Local and remote calls go through the same typed clients on
the shared Host. Opening a session locally needs no relay, and publishing it
sets up reachability only when needed. A control from another session keeps
its route to that session's owner.

## Shutdown

A JavaScript handle that changes the session works only while its Rust owner
lives. Committed receipts stay in shared storage either way.

- A callback that shuts down keeps its admission until the exact seat or name
  it was admitted through is retired. If it cannot tell whether it was
  admitted, it refuses to clean up.
- A failed browser close keeps the owner so the close can be retried.
  Disposing of the handle gives up that retry.
- Managed inboxes close before the session's attachment and Store.

## Storage and startup

`managed::Opened` owns the callback, receipt workers, attachment and Store,
and closes them in dependency order. Before it publishes the session's use and
control references, `managed::Bootstrap` saves the identity, provisional
metadata, the resource commit and a separate live marker. Reopening recovers
the original branch derivation. Startup checks workspace and receipt metadata
without restoring every held field.

The server process uses SQLite, atomic replacement of metadata files and a
directory lease.

The browser pins a workspace to each open tab and remembers the last one that opened on this device. Its IndexedDB bootstrap and the Store's exclusive Web Lock belong to the workspace. A saved workspace with missing owner metadata refuses recovery. Replacing metadata compares the previous bootstrap in the
same transaction, so a slow preparation cannot overwrite a confirmed root.
Browser metadata and Loam both require strict durability. Startup refuses
when a confirmed root is missing or storage is uncertain.

Workspace choices, held storage and receipts commit together as one registered
codec graph, and shared sizing sets the record and graph budgets. A strong
field keeps the exact grant and target generation, and typed coordinates name
each field. A nickname, row ID or serialized view grants nothing. Acquiring a
bearer link is an explicit step that saves the resulting capability.

Browser readers share the newest accepted workspace revision. A late reply
carrying an older one cannot roll back the screen or the snapshot a command
is built from. An editable candidate copies that snapshot before changing it.

A fresh Host start retires old registrations, direct routes, callbacks,
publication leases and line edit selections before anything can reach it or
supervision starts. Nickname choices, drafts, history identity, introduction
witnesses and original receipts stay. The live marker keeps observations from
an earlier run out of the new one.

## Completion and recovery

Checking a change's status, reading its receipt or adopting its result needs
the original change's permissions and its exact source witness. A
collaborator can finish their own drafts and actions, read back the original
request of their own receipts, and release those receipts. Listing pending changes
and resuming an executor need `ResolvePending`.

A receipt can be final while its executor is still held, when the outcome
commits before the worker sees the reply. Recovery carries that same executor
through settlement and cleanup and never sends the action upstream again. An
unknown receipt found cold has no executor to resume, so it stays unknown.

Saving the result of a posted line or a direct introduction needs only the
original participation permissions. It installs that one result, leaves other
workspace choices alone, and checks the returned identity, held targets,
releases and source. If the workspace intent changed underneath it, it
reports a conflict before saving anything. Saving any other result still needs
`ManageCustody` and a workspace replacement.

A moderator or a room link the session requested is checked against that
request. It is saved only into the room the request named, and only while the
manager link or entrance the request used is still held. This check reads no
seat. A link a person pastes is checked against the room's identity, and so is
a manager link an operator gives.

Activity delivers message text and attachment details apart from the file
bytes. A refused file read stays with that attachment, and opening it again
retries the same selection. The refusal does not stop messages from arriving
or grant permission to read the bytes. An expired selection is refused rather
than replaced with another file.

## Membership and direct-message lifetimes

Each directory, room and direct-message row keeps the session endpoint that
created it, and a worker restores that endpoint and the row's targets when it
starts. Installing a row, registering or subscribing, and saving a returned
capability each commit the actual callback with its selection. Replacing an
inbox, source, entrance or registration fences off that callback and retires
its worker. A room being joined under a nickname waits for its directory to
register that nickname, because the registration would fence a seat taken
before it. A room being watched needs no nickname and waits for none.

`Memberships::reconcile` leaves sibling workers and shared fields alone. One
`WorkspaceActivity` observation drives all of them:

- Private content and grant changes wake workers to recheck their sources.
  The wake carries no content or authority.
- Final executor progress wakes receipt readers even when no content changed.
- A standing reconcile reuses the snapshot from its wake.
- At startup, how many candidates are admitted does not depend on live inbox
  capacity.

Removing a row asks for it to be retired. The session keeps its task until
replies drain and it has left upstream, and a failed cleanup keeps its exact
state for a retry. An interrupted wait keeps its original receiver, and a
subscription with an unknown outcome stays unresolved. Cleanup never removes
a newer registration or membership that replaced the old one.

A direct worker publishes the inbox it actually created for the other member.
An introduction checks registrations on both sides and keeps the original
witness in its receipt. Reconnecting replaces saved live connections, and a
late adoption cannot override newer navigation. An incoming notification
cannot reopen a closed conversation. Removing a closed sidebar entry records
its departure in the workspace.

The directory holds one introduction for the exact registration and opening
for up to <!-- value ../../apps/rooms/rust/application/src/directory/introduction.rs WAIT_MS milliseconds -->10 seconds<!-- /value -->.
The client allows <!-- value ../../apps/rooms/lib/generated/application_data.ts INTRODUCTION_TIMEOUT_MS milliseconds -->25 seconds<!-- /value --> for the call, including redemption.
Waiting for a signaling route has a separate bound. Ending the wait does not
cancel an admitted change or discard its receipt.

When you send, the composer moves your text and files out of the editable
draft into a fixed plan. Typing after that, and later sends, are separate, so
saving a result cannot clear a later draft. Recovery names the original
operation, and a second message with the same text cannot be mistaken for it.

## Discovery, signaling, archives and bridge secrets

A directory reader keeps the viewer's own access grant and the directory it
reads. `ObserveWorkspace` allows named reads through access shared
separately. Pausing or revoking that grant also stops its readers.

- Background discovery workers keep the directory source that started them.
- Looking up a public name can find a durable room with no members.
- A publication witness describes the current generation and reveals no
  secret part of a link. Private rooms have no public witness.

Signaling keeps the exact directory, registered name and source that started
it. Its wrapper rechecks that selection, and the room server refuses a name
that expired or was replaced. Browser listeners own their own cancellation
and shutdown. The saved connection choice decides whether to advertise the
relay or WebRTC.

The session process keeps one checked signaling route per directory it is a
named member of. Started with `--dial-transports=webrtc`, it dials a member
that advertises WebRTC by carrying the offer, answer and candidates through
the directory that introduced the member. It also listens for WebRTC: it
registers its WebRTC locator, with its own listener's locator as the
fallback, and files an answering inbox through each route. An offer that
arrives there names the Host key in the member's registered locator, and the
accepted session is pinned to it. A member whose locator names an address or
an iroh node has no Host key there, so its offer is refused. `--ice-servers`
names the STUN or TURN servers both directions gather candidates through.

History reads the selected archive, or this session's own recorder when none
is selected. Archive reads have their own permissions and go through a file
reader the archive controls. Turning off recording erases that recorder's
history before the change completes, as the
[archive guide](../../apps/rooms/rust/archive.md#recording-in-a-session)
describes.

A bridge command keeps its exact origin and recovers the bridge password only
through the original witness. A form reader shows only what the bridge asks
for and rechecks the original session source. Fetching the password and
running the command have separate owners.

## Management

In **Session access**, choose **New access…** on the row you want to
share from. Give the resulting link to the person joining the session.
They paste it in **Session link**. You can manage the new access from
its own row. If you share twice from the same row, both entries appear
under **Created from this access** on the original row.

**Sharing it further**, under **Advanced** on the new access card, says whether a
program that has the link can create access for others. It starts at **Not
allowed**. **Limited** takes a number of levels: 1 lets them share it, and 2 lets
the people they share it with do the same. What they create never allows more than
the access it came from, and revoking that access ends it too. **Creating access
from its card** is about what its managers can create.

To let someone else manage an entry, choose **Manage…** beside it. Under
**Let someone else manage it**, select the permissions to pass on and
choose **Create management link**. The recipient opens **Session access**
and chooses **Add…** beside **A management link someone gave you**.
For example, you can let someone pause an entry without giving them
access to the conversations. Both links are secrets.

Edits and new grants check the revision they expect. Issuing a grant advances
the source's revision, so the next issuance rereads the source first.
While its receipt is retained, replaying the exact same request returns the original
result even if the source revision has advanced. A new grant can carry every management
power the source can pass on, and what it may edit is capped by both the
source's edit and issue limits. Sharing management creates a separate,
narrower control with the chosen powers.

Revocation ends access for good. Its grant record stays as a tombstone, so an
old link or ID can never reach access issued later. The terminal's list shows
it as revoked, and the editor's **Created from this access** leaves it out.

When you create access you can revoke, Rooms keeps its management entry
through pauses, disconnects and timeouts. **Revoke** ends the access
for good and removes the row. If the session reports that it no longer
holds the control, you can remove the stale entry.

For a management link someone shared with you, **Forget…** beside
**Your management** deletes your saved control. The access keeps working.
To add it back, paste the management link again. Seeing the entry under
**Created from this access** tells you it exists. That list can’t restore a lost control.

The editor keeps requests with unknown outcomes and keeps drafts on conflict.
A finished grant clears its pending form. Separate action keys stop a
finished button from submitting a form in the same click. A control without
Inspect shows only the label and permissions this viewer knows it saved.
Powers fixed when a grant is issued cannot be added later.

`glowcap apps rooms session access` gives a person at a terminal the same
controls. `issue` creates an access with observer, collaborator, or
administrator rights and prints its link once. Repeat `--allow` to add
`readFile`, `history`, or `readArchive`.
`list`, `pause`, `resume`,
`revoke`, and `forget` act on an access by the id `list` shows. The running
session holds each access's control. An attached browser holds the controls
it was given.

If issuance stops before its control is saved, `list` shows the id as unfinished.
Retry `issue --id` with the original label, rights, and `--allow` permissions.
Use `forget` to drop the reservation. Resolve it before issuing a new access
from the terminal.

Another holder of the session's management link can issue independently. If it
has used the reserved position for a different request or the original receipt
has expired, forget the unfinished id and issue again. Forgetting drops the
terminal row. A new access starts paused, and the terminal prints its use link
only after it has saved the control and activated the access.

`share-management` prints the link to
one access's control, which carries the lifecycle powers the access was issued
with. A browser that adds that link manages the access beside the terminal.
The [bot guide](bot.md) uses these accesses to attach a coding agent.

## Evidence and costs

The storage and change tests close and reopen real storage on Linux/SQLite and
Chromium/IndexedDB, and check receipt replay, unknown commit outcomes, source
loss and capacity refusal. The proofs that reopen a session store also run on
LMDB. The [foreign-field trace](../../apps/rooms/shipped.md) holds the
restore counts.

`rooms-web-proofs` drives the production page through share, issue, edit,
pause, resume, revoke, removal, conflicts, reconnect and reload, and restarts
the process peer. The release image proof recreates the session container over
its saved volume and checks that the iroh locator and both publications
survive. [Session measurements](../../bench/rooms/session-costs.md) record
locator, accept and UI projection costs. End-to-end DM latency is not measured.
