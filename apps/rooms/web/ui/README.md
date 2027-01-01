# The browser page

The design contract for the Rooms page: layout, the shared form parts, how a form decides what its fields say, where
failures appear, and how files are shown. The [Rooms overview](../../README.md) walks through the page as a person uses
it, and [Developing Rooms](../../developing.md) covers the build and the objects on the wire.

## Layout

The page has two columns. On the left is a sidebar listing rooms and direct lines. On the right is the workarea for the
conversation you have open: a topbar, the message log, and the composer at the bottom.

- **The conversation card.** Pressing the room or direct-message name in the topbar (or `/details`, or `/info`) opens a
  card with what this tab knows about the conversation: the directory that carries it, the session, and the path a
  direct line takes. A room's card is where you set your place and leave. A direct line's card closes the conversation.
- **The room link.** The room card's **Links** tab creates the room's durable link on a button press and shows it for
  copying. `/link` does the same from the composer.
- **Joining.** `/join` takes a room name or an address, never the conversation it was typed in.

Put an action where its subject is visible. A message menu acts on that message. A member card describes the person
or bot in this room. A composer command can reach the same action from the keyboard.

If a bot asks a question privately, answering in that direct conversation is enough. Its harness supplies the earlier
question when it reads the answer.

Visual rules:

- The topbar stripe and the welcome card take their color from the sidebar row that opened the conversation. The
  sidebar header's teal-to-orange fade never changes, and orange controls stay orange.
- Wrapped prose never ends with a single word on its last line, and a card heading breaks into even halves.
- A change moves what it displaces. The rows above a line that lands slide to their new places and the line rises with
  them, the welcome card grows from the size it had, a member who arrives fades into the list, a sidebar row opens and
  closes the room it takes, and a count rolls to its new figure. Nothing waits for a move: the log is laid out and
  scrolled at once, and only the drawing follows. A reader who asked for less motion is shown each change where it ends,
  and so is a page that is out of sight.
- What a reader waited for arrives where its placeholder stood. A card opens once, at the press, and its content fades
  in and grows it from the size it had. Mark such an element with `data-arrival`, and leave it off what was ready at
  once.
- A long refusal shows two lines where it appeared, and **More** opens the rest there. The message box
  grows to show its reason whole instead. A long notice opens on its own card. Every error has a control that copies its words, and its words can be selected.
- Monospace is for things a person could type: addresses, commands, code, keys, and the clock. It renders larger than
  the sans-serif text, so beside it monospace steps down one size.

## The main chat and an agent's session

An agent's session opens in a dialog over its conversation, and it is drawn from the same parts as the main chat. The
code that draws both has two layers.

- **Foundations** are the parts both views are made of: the log (`chat/Log.tsx`) with its day and author rules and its
  motion, a line and its author (`chat/Message.tsx`), a line's live card and its marks, and the composer
  (`chat/composer/Composer.tsx`) with its fitting. A foundation never asks which view it stands in. What differs reaches it
  through a slot the view fills: what stands before the lines, in their place when there are none, under a line, and
  beside the send.
  A line's card is announced once, as its line arrives. After that a screen reader hears only the words that say how the
  work stands, which name the card's button too, so the button itself says only the turn's title and that it opens the
  full record.
- **Compositions** are the main chat (`chat/Conversation.tsx`) and the session (`live/thread/ThreadView.tsx`). Each is a thin
  file that fills those slots and owns everything its view says that the other does not.

A part belongs in a foundation when a reader of either view needs it to look and act the same. It belongs in a
composition when only that view's reader needs it. A flag, or a branch on which view is drawing, inside a foundation is
a part in the wrong layer.

The main chat's own parts are the welcome card, the unread rule, the subject bar, the join card, saved mentions, a
room's typing, and the session chips beside the send. A chip whose session's turn waits on the reader says so and opens
that turn's record, where they answer. Everyone else reads whom it waits for, and their chip opens the session. The
session shows these of its own:

- Under each line that began a turn, a mark says where it was asked: in the room, in the session alone, in your direct
  conversation, or by the agent's schedule, which marks the agent's own line.
- Before anything asked, its lines say so and say who will read an ask made there.
- Beside the send, it says how the session stands and how full the agent's context is. A turn that waits on a
  question tells the member who asked it that it waits for their answer, and names the askers to everyone else. One
  that waits on an approval names the bot's operator, who alone approves. For the reader it waits on, **Answer** follows
  those words and opens the turn's record, where its question or approval is answered, so a line typed in the composer
  is never mistaken for the answer. The asker answers a question by an act that names its step, which every member's
  copy numbers, since only the operator's copy holds the request's control. While these words stand as the newest
  turn does, that turn's card tells a screen reader of each change, so the words stay quiet until the session itself
  ended or lost contact.
- A leading "/" in its composer lists the agent's own commands, and the line goes to the agent as written. Room
  commands belong to the main chat. One composer plan serves both, with the place the draft is written in as its input.
- Once the session ended or lost contact, it says where to ask the agent again in place of the composer.
- Its head names the agent and the room, and holds the agent's settings.

## Where a file goes

`main.tsx` starts the page, and everything else belongs to a folder. The table runs from the top of the page down, and
a file imports only from its own folder or a lower row, so a reader can follow the page down from `main.tsx` and read
one screen without the others. `controls/` and `behavior/` may import each other, and so may the last three.
`zig build source-check` holds that order.

| Folder | Holds |
| --- | --- |
| `app/` | The page put together: its layout, routes and browser tab. `app/start/` holds the steps that open it |
| `help/` | Help |
| `sidebar/`, `chat/`, `operations/`, `settings/`, `gallery/` | The screens. `chat/` is the conversation: its log, its members and its composer |
| `setup/`, `cards/`, `live/` | What a screen shows inside it: choosing a session and a server, the cards that open over the page, and the shared live objects a bot or agent posts |
| `message/`, `rooms/` | How a message is drawn, and how a room or directory is named and shown |
| `controls/`, `behavior/` | The buttons, fields and list parts every screen shares, and their focus, motion, scrolling and waiting |
| `session/` | Everything that talks to the open session |
| `content/` | What a message holds: text, files, links and emoji |
| `state/` | What the page knows, and the rules about it |
| `rust/`, `server/`, `browser/` | The Rust application, the Rooms server the page uses, and the browser tab |

`styles/` holds every stylesheet, `page.css` imports the others, and the
build serves them and `fonts/` beside the page.

Three objects carry a page from top to bottom:

- **The store** (`RoomsStore` in `state/store.ts`) holds everything the page shows. A component reads it with
  `useRoomsState`, and the functions in `state/all.ts` change it.
- **The session** (`RoomsSession` in `session/session.ts`) is the connection to a running session. `StateWriter` in
  `session/state_writer.ts` copies what it reports into the store.
- **The acts** are what a press calls. `SessionActs` need an open session, and `AppActs` work without one.

In `session/`, `link/` holds the connection to the session process and `changes/` holds how any change settles. The rest
is grouped by subject: `workspace/`, `rooms/`, `lines/`, `access/` and `operations/`.

## The page and its chunks

`page.js` is the browser entry point, and it runs `main.tsx`, whose `start` lists what happens from
loading the Rust application to showing the app. A second, small entry,
`ground.js`, starts the mycelium under the page ([shared renderer](../../../../ui/mycelium/live.ts)). It loads on its own so the threads come up under the
opening screen while `page.js` is still arriving. Touch-first devices and browsers without WebGPU show the
plain background. Both entries share `app/ground_link.ts`, which is how `page.js` fades
the threads away while every connection is lost. When one returns they grow in again and a few sparks run along them.

- **Production build.** The app's Vite configuration runs through Deno's pinned toolchain and publishes the entries as
  `page.js` and `ground.js`.
- **Development.** During `zig build rooms-dev`, the same configuration serves source modules with React Fast Refresh
  and proxies Rooms process endpoints to a temporary loopback backend.
- **Browser support.** Production JavaScript targets Mobile Safari on iOS 26 as the oldest engine, plus current Chrome
  and Firefox. The build adds no legacy bundle and no module-preload polyfill.

Vite splits the code at the points where a reader is already waiting for something:

- The opening screen in `page.html` covers the startup code, the Wasm runtime, and the session choice or the app.
  That chunk starts loading as soon as the page knows which one it needs, so the splash screen does not fade into a
  second wait.
- Once a session exists, Operations is its own chunk and each page is another. The directory page's shell stays in the
  Operations chunk, so opening it shows one loading shimmer.
- A live object's opened view, such as a bot turn's full record, is its own chunk, loaded when a reader opens the
  line's card.
- The first line with live cards holds the place of each card while its code loads. The waiting cards and their live
  replacements use the same frame.
- Forms a press opens load on that press: naming yourself in a directory, a member's introduction, and choosing a
  server. The rows of **Unfinished changes** load when there are changes to list.
- Help's parts catalog is the last chunk.
- A chunk downloads when the reader opens the part it draws. Pointing at or focusing a control downloads nothing, and the
  part shows its loading state until the chunk arrives.
- If `import()` refuses a required chunk, the opening screen is marked lost. That rejection does not reach the window's
  error handler, so the page handles it directly.
- While a chunk loads, the page shows the shimmer an Operations page uses while waiting for its first answer.

State lives in three places:

- **The store.** One Zustand store holds the facts the page draws, and components subscribe through `useRoomsState`
  selectors. It has no persistence middleware and holds no live capability, because Rust holds every reference.
- **The component.** State that belongs to one control stays in that component, such as an open emoji tray or the
  composer caret.
- **Never the DOM.** An element's own value outlives its control closing or the conversation switching and would come
  back carrying an old intention, so UI state is never read from the DOM.

## Shared form parts

Every card and page builds its forms from one set of parts, styled in `styles/forms.css` beside the components `Field`,
`Confirm`, `ModalHead`, and `Button`. Help's parts catalog shows them together.

A new surface starts from the closest existing pattern on this page, and a change is judged from a screenshot of each
state it touches. The parts catalog's samples carry content as long as a real reader's, such as a line wider than its
box, so a screenshot shows where it wraps or clips. Page copy, help, and refusals describe the product as it is decided
now, so an option still under discussion stays out of them until it is chosen.

### Fields

A question is a `Field`. It wires together a label, the refusal its answer received, the control, and a sentence under
the control. Screen readers announce all three in the order they appear.

The two slots around a control hold different things, and every form on the page keeps this rule:

- **Above the control** goes what the reader must fix before the answer is accepted: the refusal.
- **Below the control** goes what only informs the answer: the guidance sentence.

This way a refusal never pushes out the guidance that would fix it, and on a phone it stays above the on-screen
keyboard. Every field-level refusal goes through `Field`, which enforces the order in one place.

A single-line field is the standard touch height (`--field-h`). A button next to it in a `field-row` lines up with the
control.

### Actions and confirmation

The actions a surface offers sit in an `actions` row at the end of the line they belong to, with the committing action
last. Only a card's own footer spans the full width. A row holds at most two acts, which fit a card on any screen. A
well that offers more gives each its own line with `EntryActs`: the subject, then its one act at the column's right
edge. The subject names a thing and the act is the verb: **Server address**, then **Manage…**, whose card holds the
edits first and the removal last. An act that answers a status, such as **Reconnect**, sits on the line that states it.

When one slot shows different actions by state, each gets its own `key`. Otherwise React reuses the element, and a click
that changes the state runs its default action on the new one: a **Done** that becomes a submit button submits the form.

An action that takes something away ends its label with an ellipsis and opens an inline `Confirm`. The confirm says in
one sentence what will be lost, then offers a way out and a red button that commits, so leaving, deleting, or revoking
never looks like joining. Focus moves to the way out, Escape takes it without closing the card, and choosing to keep
returns focus to the action that asked.

A confirmed act that a save in flight holds back takes `useConfirmedAct`. Its button shows busy, the way out still takes
it back, and closing the card meanwhile does not replace it.

### Lists, doors, and sections

- **`entries`** is a list of things the surface knows about. Each entry has a head (the name, a short fact, and its
  actions at the end of the line), with longer facts underneath.
- **`launch`** is a row that opens another card: a mark, a name, one sentence, and the action at the end.
- **`choices`** is a question with one answer from several: one box with a row per answer, and the chosen row tinted. A
  row may hold what its answer opens, such as the checkboxes under **Custom**, lined up with the row's words.
- **Sections** are an overline title over a `well`.

Session setup, the Settings tabs, the room and directory cards, and every Operations page use only these parts. The
Settings tabs divide by subject:

- **Connection** holds the directory and server addresses.
- **Session** holds where the session lives, whether it keeps messages, which archive keeps them, and the access
  links to it.
- **Holdings** holds what the session is holding: room links, shares from an archive peer, bots, operations
  capabilities, and the attached-session link.

### Pages under an Operations page

A second job on an Operations page gets a page of its own, such as **Deployment** under **Operator**. `state/operations/panes.ts`
lists it beside its parent with its address word, and whatever opens the parent opens it. `operations/Subpage.tsx` draws the row
that leads there, with a tag for how it stands, and the head that leads back. The parent stays marked in the navigation.

### Sub-cards and files

A form that takes a pasted capability opens its own `Submodal` instead of sitting on the tab that owns the subject:
attaching a session, choosing an archive peer, issuing access, and replacing stored state. Adding a bot is one field
under the list it adds to, so it stays on Holdings. A label ending in an
ellipsis opens a card rather than committing, and the commit button is at the foot of that card.

Closing Settings with an unsaved form asks first, in a dialog over it (`CommitmentPrompt`). Changing tabs asks the same
about a pasted bot link and a typed server address, because each field leaves with its tab. A card asks before
it closes over a typed server address, a name for a directory, a member's introduction, a bridge identity or an answer to an agent, whichever
way it is left. An untouched form is never asked about.

Leaving the page asks the same question over the forms that go with it. The surface says so once with `GoesWithPage`: the
content area, where the conversation and the Operations panes are drawn, the standing menu in the header, and the open
conversation's card. Every `useChangeGroup` under it is covered. Settings, a directory's card and a member's card stay
open over the move, so nothing asks about them.

`holdHistory` holds Back and Forward, and puts the address back until the question is answered. Any other control that
moves the page asks through `useLeavePage` before it changes what is open. A link on a card or in Settings closes that
as well, so it asks with `"everything"`.

Words out of sight count too: in a menu or a form that has closed, or on another tab of the card. **Keep editing**
brings them back (`reveal`, and `onShow` on the tab's `SurfaceScope`), so the reader sees what the question was about. An
act pressed on one tab, such as sharing the session, keeps that tab. A
menu under a card stays closed, since it would open over that card. So does one that a narrow page has no room to draw.

Confirming **Leave** asks the same about the forms on the page being left.

**Discard changes** drops the words before the move is tried, so a move that is then refused, such as a `/join` or an
invitation, does not bring them back. While a confirmed **Leave** waits for a save, Back stays on the page, and **Stay** on the card withdraws the
leave.

These move without asking:

- a change after the `#` in the address bar. Any other edit there reloads the page, so the browser asks
- a tab whose session is open in another one, which follows the room picked there
- the sidebar row of the conversation already open, or an open room's exact name typed in the field above or after
  `/join`, which go nowhere
- the links between **Operator** and **Deployment**, because neither page holds a form that would ask

A press can take a while to open its room, and the reader may start typing on the page meanwhile. What they type counts
as newer than the press, so the page stays, the room waits in the sidebar, and a notice says so (`keepsTyped`). If the
address had already moved to that room, it comes back, and that history entry is the page's own again. A `/join` or
`/msg` counts from when it was submitted, though it can wait behind a message still sending. A name half typed in the
sidebar stays there whatever the page shows.
The page waits for one opening at a time: a later press, an invitation included, gives up the one still under way.

The join card's own fields are not asked about. What is typed there stays while the reader goes elsewhere and comes
back, and a link to a different room replaces it. So does a press that names one, such as a room another person offered.
A press that names only a directory changes where the typed room would open.

A card waits for a form being saved. After a second of that wait it asks, because a save can wait as long as a lost
connection does. With nothing typed there is nothing to ask, so the card closes by itself after that second.
A save left behind holds nothing after that, and the card opens again without what was typed.
A change of room access, an answer already sent and a link already being added hold no card. All of these go on, and a
refusal then arrives as a notice.

A form whose text would be lost by a reload says so with `useUnsavedForm`, or with `useChangeGroup` when closing it asks
first. The page then waits before it reloads itself onto a new build. It waits as well while a failure stands in a
notice or on the card its **Show** opened, because that may be all that says it. A notice raised behind another tab
keeps its time for the reader's return, so that page waits for them too.

A file picker is a `FilePick`: the platform's file input, made transparent and laid over a face the page draws, because
the platform's control cannot be styled.

## The operator page

The operator page is built for a directory with more rows than fit on one page.

- Each inventory offers its rows as sources with two parts: the lowercased text a search matches, which every row
  provides, and the work of building the row, which only rows on the requested page pay for.
- A count is the directory's own number of matches, not the number of rows sent.
- Every category is the wire row plus the action that retires it where one exists, so search, paging, and bulk retire
  are written once.
- A row's box ticks it, and one act retires every ticked row. A tick names the row as it was shown, so a row that has
  changed since stays. A new search or filter clears the ticks of the lists it changes.
- A list's heading opens the questions that narrow it. The directory answers them with the search, so they cover rows
  the page has not loaded. When it has more matches than the page holds, every list but **Rooms and their links** also
  offers to retire them all.
- That bulk retire handles a bounded number of rows per call and can stop partway without losing progress.

## How a form decides its answers

An empty field is an answer to a question. Opening a room from a link, pressing "add a room" in the sidebar, and loading
the page fresh ask different questions, and one saved form cannot answer all three.

`state/joining/intent.ts` decides. Every surface that can put a question in front of the reader files an **act**: a record of where
the reader came from and what that names. Each field then takes its value from the strongest evidence available:

| Evidence  | Means                                                                            |
| --------- | -------------------------------------------------------------------------------- |
| `edited`  | The reader typed it here, under this act.                                        |
| `named`   | The act said it outright. A link to `/room/general` names that room.             |
| `implied` | The act did not say it, but where it happened allows only one reading.           |
| `recent`  | Not in this act at all: what this browser used last, saved when a join succeeds. |
| `default` | Nobody has an answer, so the application offers its own.                         |

An act has one of three sources, and each is something the reader did:

- `press`: a control on this page.
- `link`: an address the reader followed or typed.
- `restore`: this browser reopening what it had open.

When the application shows something on its own, it files no act, which would put words in the reader's mouth. The last
real answer stays in place, and so does anything half-typed.

Two consequences are easy to get wrong:

- **An act that names an empty value still beats a remembered one.** A link to a room in this page's own directory says
  nothing about where. That silence means "here", and it is an answer.
- **An override belongs to the act it was typed under.** A press that names another room drops it, without
  anything needing to clear it. One that names only a directory keeps it.

`test/ui/state/joining/intent_test.ts` covers the precedence, and `test/lib/routes_test.ts` covers which act each route files.
Other forms hold values that belong to one control and are cleared when it closes, so they need no act. A form that
starts keeping a value across screens needs one.

### The join card

The join card, in `state/joining/joining.ts`, is where this is used.

A join, room, or directory URL carries what it names beyond its path in the
fragment, after `#`. The page reads those fields, and they stay out of the
request sent to the page host, because a destination can be a capability.
A session-attachment offer shares the fragment and leaves the other fields
intact when it is consumed.

- It states what it is answering once, in its opening line: the address that was followed, or nothing in particular
  when opened from the sidebar.
- Pasting a room link into the address field retitles that field and redeems the link, instead of asking for a room name
  on a peer.
- Until the named directory answers this tab, the card's one button is **Connect**. Pressing it waits for an answer and
  shows any refusal on the address field. An address that has never answered is dropped rather than redialed.

The connection words separate a directory that never answered from one that answered and then dropped:

- **Connecting…**: the first answer is still on its way.
- **Reconnecting…**: the directory answered before, dropped, and the page is trying again.
- **Not connected**: the directory answered before and is still unreachable. Its card offers **Retry connection**, which
  starts a fresh reconnect window.

Most drops end within a moment, so the page says these words only once one has lasted <!-- value state/rooms/directory.ts CONNECTION_DROP_MS milliseconds -->2 seconds<!-- /value --> (`state/rooms/directory_drops.ts`).
Whatever a press depends on reads `session` and stops at once. Whatever describes the connection reads `saidSession`, so
the sidebar, composer, member list and Settings change together. What names the reader reads `saidNick`, which outlives a
drop. The directory's own card describes it as it is.

When a directory drops, the rooms you already joined stay in the sidebar and show **Not connected**. These words describe a
directory. The roster lists current room members, and leaving removes that membership while their messages remain.
Directory registration and a direct line have their own lifetimes, so leaving a room disconnects neither.

A direct line displays **Closed** when its saved route has ended and needs a fresh introduction. Its history remains
readable. When the peer that exported a direct line is lost, that saved line closes, even if it never became ready. If
the workspace refuses that update, the closing is kept for a retry.

### The sidebar's room panel

While the join card fills the workarea, the sidebar's room panel is a second view of the same card: one room name, one
lock, one destination. Both read from the card's answers, and a change on either side shows on both.

- Picking a directory in the panel writes the card's address, and typing in the panel's field writes the card's room
  name. These picks are edits, so they file no act and leave every other answer in place.
- The last row of the directory menu is for an address this tab does not know yet. On the card, it puts the caret in the
  field the menu hangs from. The panel has nowhere to type an address, so it hands over that same field.
- Opening a conversation puts the panel away.
- With a room open, the panel names the directory of the room you are reading. Switching to another directory is an
  ordinary press that files an act and ends in the card's address field.

## Failures and pending work

A failure appears on the thing that failed, with the retry attached to it, and it interrupts nothing else. In order of
preference:

1. **The action's own widget** keeps its control and shows the reason. A message bubble shows **Not sent** with a retry,
   and a refused form answer appears above the field that asked.
2. **A system line in the conversation**, when the action has no widget of its own. The line includes the way forward.
3. **The surface that owns the claim**, for a condition that stays true. For example, the directory card says so while
   nobody can reach you for direct messages.
4. **A toast**, for a failure whose home is already gone. It stands for as long as its kind and length need, holds its
   time under a pointer, with the focus or behind another tab. A repeat raises the one already standing: it is read out
   and timed again.
5. **A modal**, only when nothing can continue until the reader answers. That means the join card and taking a capability.

Logging to the console a failure the reader should see hides it.

A reason whose control is already beside it is a `Said`. A failure that brings its own way forward is a `Refusal`: what
happened, what to do next, then the acts. Say the cause the page knows, and name each cause apart where the next step
differs.

The acts settle to a string, where empty means success and anything else is the rendered refusal. A press's
work returns that string, and `useAsyncAction` holds it as the press's `why`, because the act renders the failure
and the screen never sees the error. A screen that awaits an act outside a press settles it with `actionRefusal` in
`behavior/async_action.ts`. `zig build rooms-web-page` proves a change to the attach path.

A success is also shown where the action happened:

- As its own checked line under the actions row ("Listed here as lobby."), never inside the row, so the buttons stay
  put.
- Or as the well changing into what the action made, such as a link's copy field replacing the button that created it.

Pending work belongs to the action that started it. `session/changes/lifecycle.ts` records its owner, phase and
outcome separately.

- The session-effect bar lists kept changes that lost their owner after a failure or a restore. A reply that was cut
  off never proves that a change failed.
- **Session settings** opens the same list while any change is unfinished, including final unknown outcomes nobody
  is watching any more, and offers nothing when there are none.

`session/changes/gestures.ts` covers the generated list of commands:

- Two changes to one line conflict, and so does retiring a conversation or directory while it is in use.
- The effect limit caps how many actions are kept. At the cap, the page asks the reader to finish or recover work it
  already holds.
- The caller limits how long it watches each receipt, the runtime owns the executor's watch windows, and the page adds
  no retry loop of its own.
- A revision conflict means the workspace intent changed after the gesture was prepared. Receipts and held storage
  committing beside it never cause one ([ADR-0072](../../../../docs/decisions/adr/ADR-0072-workspace-intent-fence.md)).
- Diagnostics on a kept change show its elapsed time, owners and last eight phase changes, without message bodies or
  capabilities. Session resource counts cover active workers, reads, receipts, listeners and subscriptions, and return
  to zero on close.

Presentation follows `behavior/presentation.ts`:

| Feedback                                                                                 | Delay                        |
| ---------------------------------------------------------------------------------------- | ---------------------------- |
| Pressed control's busy decoration, placeholder for earlier history                       | <!-- value behavior/presentation.ts BUSY_DELAY_MS milliseconds -->0.4 seconds<!-- /value -->                        |
| Sending message                                                                          | <!-- value behavior/presentation.ts SENDING_DELAY_MS milliseconds -->1 second<!-- /value -->                           |
| Joining or reconnecting decoration                                                       | <!-- value state/rooms/directory.ts CONNECTION_DROP_MS milliseconds -->2 seconds<!-- /value -->                           |
| Failure, permission change, disabling a conflicting control, releasing a settled control | Immediate                    |
| Dimming a control another act disabled | <!-- value behavior/presentation.ts BUSY_DELAY_MS milliseconds -->0.4 seconds<!-- /value --> |
| Supported Stop action                                                                    | Immediate, in reserved space |

Progress clears as soon as its work ends. A delayed spinner never extends the effect, keeps a settled control
disabled, or postpones a failure.

`useAsyncAction` owns a control's refusal and cancellation signal. Closing a card drops its presentation, while the
session keeps admitted work and its original receipt. An act that changes something the reader will meet again, such
as a leave or a revoke, passes `useLateRefusal`, so a refusal that lands after its control is gone, or while the
surface around it is hidden (`SurfaceScope`) or its card is closing, becomes a notice saying what it was about. A
surface that shows its own refusals gives each to `useSayLate` for the same notice. A partial file send retains its
posted line, and its recovery never makes a replacement message from the bubble's text.

A form on a card with one save uses `useFormSave`, which joins those with the wait on closing: a
refusal keeps the card open to say why, becomes a notice once the card has gone, and is not there when the card opens
again. The form gives the `settling` it returns to its `useChangeGroup`.

A refused join is kept as it was asked for, and **Retry join** asks the same directory for exactly that again, with a
nickname changed there since. A link is told apart by the link, never by its name. Any refusal keeps a private room
made from the sidebar, and a wait keeps every join. It goes once the join lands, the reader dismisses it, or they leave
that room or its directory.

A room whose name is taken is not offered again. Neither is a private room that was made, or may have been, and the
reader is told where to look for it. One the reader gave up on can be, once the page has left the room it made.

The sidebar shows the join refused last. While the join card names that room, the card gives the reason instead
(`cards/JoinFeedback.tsx`). While the sidebar is hidden, or a held room of that name stands in its place, a notice does.
On a phone the rooms list covers the join card, so the list offers the refused join and any other refusal is a notice
(`cards/join_late.ts`).

A directory's wait holds every room it covers while it runs, and afterwards speaks only for the room it was said of.
Opening a room still to be joined says the wait there. So does pressing its retry, which stays barred until the wait
runs out (`useJoinWait`). A new link pasted for the room is not held.

A refused message or edit says why once (`session/lines/send_refusals.ts`): the composer counts a wait down, and
the line gives any other reason. Once the reader is in another conversation, a notice names the one it was for. A wait
holds its composer, and the line queued behind the one that met it, until it runs out. A reply refused in a thread is
always a notice too, because the thread may have closed over its line.

Refused work goes back to the composer unless the reader has typed since. Then a command is offered as the last thing
sent, and a line waits on its own **Not sent** message with its files (`unsent` in `state/chat/conversation.ts`), to send again or
discard. A line whose words went back can be discarded too. A change put away while it is sent comes back the same way,
or its line says why.

A change waiting behind another send goes as it was submitted, and what is typed into it since stays in the field. One
put away while it waits is not sent. A line is **Not sent** as well when the draft write ahead of it ends without a sure
answer (`test/ui/session/lines/composer/unsent.ts`).

A line whose answer was lost says **Not confirmed**, and stays so when sending it again is refused, because the first
send may have arrived. The session's receipt settles it. One that turns out to have arrived is not
reported as refused. The room matches a plain message by the name of its first
send, so **Send again** adds no second copy while the room remembers it. One with files, and any direct message, has no such name. Its line says
that it may post twice, and keeps its words and files rather than return them to the composer
(`test/ui/session/lines/composer/in_doubt.ts`).

An answer being written to an agent stays in its field while the connection to the agent breaks, and can be sent once it
is back (`live/transcript/Request.tsx`).

A command acts on the conversation it was typed in, even when it waited behind a send while the reader opened another.
Its refusal is a line there, and never holds that conversation's messages. What was picked beside it keeps for the next
line.

Editing a message, or pressing a control that writes a command for the reader, sets their draft aside with its files.
The band over the field says so. Sending, **Escape** and the band's close button bring the draft back. The session keeps
the draft all the while and never hears the edit or command, so what comes back is what the session keeps by then
(`test/ui/session/lines/composer/interrupted.ts`).

The × on a sidebar row and the one beside the title do the same thing (`rooms/leaving.ts`), and so does `/leave`. They
leave at once, unless that loses something the reader could not get back: a line not sent, picked files or a draft, a
room that would be deleted, the way into a private room, or a manager or moderator link. Then the card opens and says
which. `state/chat/leaving.ts` holds that list. **Leave** on the card always asks.

One closed from another tab, or replaced when its peer registers again, raises a notice for what
this page alone held. So does access to a shared session that is paused or withdrawn. Closing or reloading the page asks
first over the same work (`state/view/build_reload.ts`), an upload, an unsaved form or a refused join
the reader would have to fill in again.

How each kind of change shows while it is pending:

- Withdrawing a line hides only that line's pending change, and its place and any refusal stay visible.
- Draft synchronization keeps local text editable. After a temporary failure, **Retry sync** is available with
  participation access. If another tab changed the draft or the destination changed, the composer keeps the local
  text available to copy. **Use session draft** replaces this conversation’s local draft and selected files with
  the session’s current text.
- The session keeps a draft for each conversation and one for each of a room's threads, so an agent's session in a
  room keeps its draft across a reload. A room keeps drafts for as many threads as it holds
  open. A draft past that stays in the tab, and its notice says to send or clear another thread's draft before
  **Retry sync**. A direct conversation is its agent's thread, so its session writes the conversation's own draft.
- Access edits keep recovery beside the original control. Entry action groups wrap within their row on phones.
- Typing expires with its authority and records a bounded diagnostic instead of a toast per keystroke.
- Typing starts at a keystroke, never at focus on a draft kept from earlier, a draft put back after a refused send,
  or a change to a line already said. `test/ui/session/lines/peer_typing_test.ts` proves how typing renews, and
  `test/ui/session/lines/typing_test.ts` proves how a line stops it. A line picked up after a reload lands with no
  word to typing, and the next renewal says a member who is typing again.
- A reader's page clears a member's indicator when that member leaves or goes offline.
- The Send button keeps the caret in the field, so pressing it is not a pause.
- Sidebar-close and archive-drop refusals stay on their rows.

A room post carries a bounded operation identity to its own membership's notification. The page reconciles that
identity with its optimistic bubble before rendering an echo, and nickname, text, and arrival order never establish a
match (`test/ui/session/lines/send_receipt_projection_test.ts`). A new membership generation retires
authority over old lines, and in an archive refresh a retired request cannot bring back a revoked row.

Progress and results use scoped status regions, and refusals use the initiating surface's alert. Keyboard and pointer
activation share one guard. Reduced motion changes animation without removing state information or Stop.

`async_action_test.ts` covers cancellation and timing. The admission, acquisition, draft, state writer and
send-receipt suites cover ownership, replay, overlap and identity. `rooms-web-responsiveness` runs the production page
as two people over a delayed transport and enforces 100ms local feedback and 50ms main-thread task budgets on its
declared profile.

Every sentence a reader sees lives in `lib/text/`.
`zig build source-check` refuses a reader-facing string literal in a component.

## Files in the log

`state/chat/media.ts` decides how a file is shown, and there are four cases:

- **A picture** shows in the message line and opens full-screen, fitted to the window. If it is larger than the window,
  a click or the zoom control shows it at actual size, and the view scrolls.
- **A video** plays where it was posted and also opens full-screen.
- **Audio** gets a player and no viewer, because a player is all a listener needs.
- **Anything else** is a row with one control, which fetches the bytes and hands them to the browser to save in a single
  press. Files the browser could run as documents are held as plain bytes.

Rooms draws SVGs as images and displays the resulting PNG. **Download** saves the original SVG as plain bytes.
The preview cache can reclaim older drawings when it fills. The open viewer holds its drawing until the reader
leaves or steps to another picture, and opening a reclaimed picture draws it again.

The log does not jump as files arrive: the sender measures a picture before posting it, the message records that size,
and the reader reserves that space, shimmering until the bytes arrive.

The viewer is an overlay beside Settings in `app/Layout.tsx`, not inside a message. Clicking its backdrop dismisses it, as does
Escape, which dismisses every overlay. It has none of Settings' frame: Settings is a form with fields and a title, and a
picture is the content itself.
