---
type: static
description: The limits of the Rooms application itself, one short section each, and what to do inside them.
audience: human
sources:
  - resource: /apps/rooms/web/ui/setup/SessionSetup.tsx
  - resource: /apps/rooms/rust/application/src/
  - resource: /apps/rooms/rust/services/src/
---

# Rooms limitations

These are the limits of Rooms itself. The library's limits, including
transports and browser reachability, are in
[known limitations](../../docs/boundaries.md). [Operating Rooms](operating.md)
explains the server these limits belong to.

## Platforms

Rooms runs on Linux and macOS hosts and in Chromium-class browsers. One Rust
implementation runs every Rooms service and the browser application, and
TypeScript draws the page.

Windows and file locking on other filesystems are untested. Tor check
coverage is listed in [stability](../../docs/stability.md#checks-by-area).
No end-to-end Rooms throughput or latency result is published. The
[session cost report](../../bench/rooms/session-costs.md) records component
measurements.

[Install glowcap](host.md#install) says how the macOS packages are signed and
what to do when macOS refuses one.

## One host per deployment

Everything durable, kept messages included, lives in the directory and session
state volumes. Back each up as one unit while the stack is stopped. Rooms
cannot snapshot a running store, and one directory's rooms cannot be spread
across hosts.

## Connections to one server

A listener serves <!-- value rust/platform/src/serving.rs CONNECTION_LIMIT -->128<!-- /value --> connections at once. Every browser, bot and shared session
counts as one, and the next to arrive waits until one ends. A server
announced over iroh, the default for a deployment, also limits how many
browsers reach it through its web page.
[The web launcher](operating.md#the-web-launcher) says how to raise that.
Nothing keeps one person from taking many connections, so somebody who can
reach a server can fill it.

## Unread messages

If a client stops reading, it can hold up to
<!-- value rust/application/src/room/inbox/queue.rs MAX_MESSAGES -->256<!-- /value --> unread messages, then gets an error and must subscribe again.
Cancelling, overflowing, replacing, or leaving releases the files attached to
its unread messages. The browser client keeps a read pending during ordinary
use.

## Sessions instead of accounts

The session chooser marks **Sign in** as **Not available**. To attach from
another device, open the session link there. Anyone with that link can use
the access it carries. Give each person a separate link so you can revoke
one without disconnecting everyone else.

## A page the server forwards

A room knows a member again when the member's connection proves the member's
key. A session you run proves it over iroh, the default, and so does a page
that reaches the room through a `noise-relay` listener. A page that a Rooms
server forwards to the room's iroh or TCP listener proves none, so after a
reload the room treats it as a new member. A turn it asked a bot still waits
on the member who asked, and only the bot's operator can answer or stop it.

## What a shared session keeps

Every view attached to a session shares its network identity and its state:
directories, archive choice, capabilities, peering, history, live files,
operator actions, listener and IRC administration, and visualizer
publication. Browser `File` handles and object URLs stay on the device that
made them. The browser keeps its workspace in IndexedDB. Reopening the page in the same browser profile restores its saved grants and links. A reference tied to a connection still
needs the peer that issued it to be reachable.

## Bridge passwords

A bridge password never enters ordinary views or exports, as
[the managed sessions decision](../../docs/decisions/adr/ADR-0045-managed-rooms-sessions.md)
records, and [Operating Rooms](operating.md#the-session-service) says where
the password is stored.

In a bridged room, nobody is on IRC until they link. The directory's server
holds the nickname and login they linked with in memory, so a reloaded page
returns as the same person on IRC. It never writes them to disk.

Disconnecting from IRC, cancelling while a reloaded page links again,
restarting the server or closing the network forgets them, and the member stays
off IRC until they link again. The server keeps the
<!-- value rust/application/src/server/irc/gateway/kept.rs MAX_KEPT -->256<!-- /value -->
identities used most recently.
A connection that proves no key, such as plain TCP, has nothing kept.

## Attachments and shares

- A live attachment stays available only while its room or direct
  conversation, and its session, are open. A member archive the reader chose
  may keep the same message's bytes and serve them after a restart through its
  own scoped capability. The session saves neither copy to disk, and it never
  records that an archive kept one.
- A file sent in a direct conversation through a shared session, from a bot, a
  command, or a page attached to that session, is copied into the session's
  memory before the message is sent, and served from there. The message waits
  for the copy, which may take <!-- value rust/application/src/content/session/effects.rs OBSERVATION_MS milliseconds -->20 seconds<!-- /value --> plus one second for each <!-- value rust/application/src/content/session/effects.rs DIRECT_COPY_BYTES_PER_SECOND bytes -->128 KiB<!-- /value -->. A sender that takes longer, stops answering,
  or leaves first has the message refused. The session keeps up to
  <!-- value rust/application/src/files/sources.rs MAX_BYTES bytes -->64 MiB<!-- /value -->
  and
  <!-- value rust/application/src/files/sources.rs MAX_SOURCES -->128<!-- /value -->
  of these files. A new send drops the oldest to make room, even when that
  send then fails, so an old file can stop opening while its session still
  runs.
- A file already delivered this way stays readable by the person who received
  it after the access that sent it is paused or revoked, and after its message
  is withdrawn. It stays readable while the conversation is open, until the
  session drops it or restarts.
- Room-link invitations are saved with the session. A browser session and a
  shared session both keep the link until the reader accepts or dismisses it.
- Received archive shares last only while the session runs. A live share ends
  with its session or after one read. A durable offer's link is served by this
  browser tab. The reminder on the conversation card is not saved, so a
  restart forgets the reminder and leaves the share in force.

## One-shot invitations

An invitation is a link that lets one person into a room, once. It does not
tell that person the room's entry link. A room holds
at most <!-- value rust/application/src/server/rooms.rs MAX_ROOM_INVITATIONS -->64<!-- /value --> live invitations, and an IRC bridge holds the same number.
An invitation ends when someone is admitted with it, when the member who made
it leaves, or when the room closes. A server restart does not keep
invitations. If the answer to a claim is lost, the same receipt can claim again
and still admits one person, and a different receipt is refused as already
claimed.

The person an invitation admitted can join through it again from the same
connection and keeps one place in the room.

If you remove a room before the join reply arrives, others may still see
you there. Your session needs the seat returned by the room to leave it.
If the reply never arrives, you disappear from the live roster when the
session disconnects from the room server. The usual
[grace period](#keeping-a-room) still applies before an empty room is deleted.

## Retries

The session keeps the operation ID and result of its last
<!-- value rust/application/src/content/session/custody.rs MAX_EFFECTS -->8<!-- /value --> finished changes, and a change that has not finished is never
dropped to make room. The browser never retries an uncertain send, edit,
withdrawal, operator change, listener change, or IRC change on its own. A
change replayed by hand after it has left those may happen twice. A message
is the exception while the room still holds its line: the room answers a
message sent again under the same operation ID with that line and adds no
second one. The room stops holding a line when it is taken back or erased,
when newer lines push it out of the room's recent lines, and when the room
server restarts. A room bridged to IRC keeps no lines, so it remembers only
your last
<!-- value rust/application/src/content/session/custody.rs MAX_EFFECTS -->8<!-- /value --> messages there.

A room message the page shows as **Not confirmed** offers **Send again**
once the session no longer holds its first request. Sent again after the
room stopped holding the line, it is a second message if the first one
arrived. A message with files, and a direct message, get no **Send again**.
Their words go back to the message box.
Private-room and durable-authority changes keep a pending result and a
recovery key until they resolve.

## Delivery receipts

A room's senders share each reader's unread allowance
([Unread messages](#unread-messages)) and
<!-- value rust/application/src/room/inbox/queue.rs MAX_MESSAGE_BYTES bytes -->2 MiB<!-- /value --> across pending text and unread messages. Receipts keep order and
match each answer to its send, but a retry is still unsafe.
[ADR-0044](../../docs/decisions/adr/ADR-0044-member-owned-archives.md)
records the contract and its measured costs.

## Keeping a room

Joining with `open` or `enter`, or holding a room's entrance, gives no right to
keep the room. Creating a managed room returns a manager link you can pass on.
It controls the room's registered public name, its entry links, and its
moderators.

- A room is deleted once nobody holds a seat in it. Its messages, links,
  subject, settings and registered name go with it, so anyone can then make a
  new room under a public name. A room run by an IRC bridge stays with its
  bridge.
- Leaving gives your seat up at once. Losing your connection, or closing the
  page, holds it for
  <!-- value rust/application/src/server/rooms/vacancy.rs PUBLIC_SEAT_HELD_MS milliseconds -->300 seconds<!-- /value --> in a public room
  and <!-- value rust/application/src/server/rooms/vacancy.rs PRIVATE_SEAT_HELD_MS milliseconds -->300 seconds<!-- /value --> in a private one.
  Until then no other room can take a public room's name.
- A shared session that stays connected keeps your seat while your browser is
  closed.
- A restarted server doesn’t know who was in a room. Every room it kept stays
  that long after the restart, even if everyone comes back and then leaves.
- An entry link grants no management.
- If every copy of the manager is lost, the directory operator has to recover
  one. Passing the manager on gives the other holder management too, and you
  keep yours.
- Revoking an entry link blocks later admission through every old copy, and
  members who already subscribed stay. In a private room, a member who leaves
  or loses their connection then needs a new link to come back.
- An entry link lets its holder in to post. Moderating a room leaves a link
  told while it was open working, so revoke the link to close that way in.
- The current manager can unregister the room. That retires its public
  entrance and moves it to private access while its room link, moderator,
  manager, and existing memberships remain. Another room can then take the
  public name, so registering this room again may meet a name collision.

## Two tabs on one local session

One tab at a time can open a local workspace. Close its other tab and choose **Resume workspace** to use it here. To work together from several tabs, attach separate browser workspaces to one shared session.

## Links in a room subject

A member can set a room subject that holds an `ocapn://` link to an object, and
every reader sees the link. The browser and terminal clients offer it to copy
and do not redeem it or draw the object, so you take part through whatever
client that object comes with. The room passes the link on unchanged, so
whoever sets it decides what holding it allows.

## Directory listings

A watch starts from at most <!-- value rust/application/src/directory.rs MAX_ROWS -->256<!-- /value --> current room publications. Past that, the
client receives a truncation event and keeps receiving later changes. A list
returns up to <!-- value rust/application/src/directory.rs MAX_ROWS -->256<!-- /value --> rooms a page. A room that closes between pages does not
shift the rest, and a room open for the whole walk is listed exactly once. A
room that opens behind the cursor shows up on the next walk or in a watch.

## Peering

Peering lists one room in another directory. Whoever joins connects to the
room’s own directory, so both must be able to reach it. The source restores the
room’s sturdy reference once. The listing lasts until the publisher
revokes the lease or its directory connection ends. The two directories
keep separate memberships and grant no general access to each other.

## IRC

The bridge and gateway translate messages. Rooms neither links IRC
servers nor runs CapTP over IRC. An IRC server can inject lines into
the exchange, and each line has a 512-byte limit. Edits and offers to
share a file or room stay in Rooms.
[ADR-0043](../../docs/decisions/adr/ADR-0043-rooms-identity-and-authority.md)
explains why Rooms keeps IRC at the application boundary.

- The bridge mirrors one channel into an ordinary Rooms directory and is
  read-only unless the operator chooses two-way mode with TLS and SASL
  credentials. Two-way posts use the bridge's registered nick and a visible
  `<nick>` prefix. IRC sends no acknowledgement for a channel message, so a
  TCP failure at the wrong moment may lose the last message. A member's post
  that may have reached IRC is not sent again under the same request.
- The IRC server maps only existing room names IRC can address. It fixes a
  nickname for the connection, because Rooms grants names per capability and
  cannot rename across several memberships at once. Rooms names outside IRC's
  alphabet get aliases that hold for the connection, and the server says so.
- Messages, subjects, and file links that do not fit IRC are reported
  instead of cut short or dropped. `LIST` leaves out, with a notice, foreign
  room publications that carry no member count and Rooms names IRC cannot
  address.
