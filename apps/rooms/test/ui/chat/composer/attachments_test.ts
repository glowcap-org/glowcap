// The rooms store's immutable attachment update boundary.
//
// Parallel transfers are coalesced before they arrive here. This proof holds
// the other half of that contract: one batch changes every named file with one
// history replacement and one reader notification, while untouched lines keep
// their identity.

/// <reference lib="dom" />

import "../../../support/match_media.ts";
import { assert, assertEquals } from "../../../support/assert.ts";
import { fakeHandle } from "../../../support/attached_link.ts";
import type { RoomsTab } from "../../../../web/ui/session/tab.ts";

const state = await import("../../../../web/ui/state/all.ts");
const store = new state.RoomsStore();
const types = await import("../../../../web/ui/state/chat/conversation.ts");
const { isUnsent } = types;
const { dirId } = await import("../../../../web/ui/rust/directory_id.ts");
const { MAX_MESSAGE_FILES } = await import("../../../../lib/generated/application_data.ts");
const { MAX_SCROLLBACK } = await import("../../../../lib/limits.ts");
const { addFiles, pastedFiles } = await import("../../../../web/ui/chat/composer/files.ts");
const { registrationId } = await import("../../../support/registration.ts");

Deno.test("parallel attachment progress is one immutable store update", () => {
	const room = state.ensureRoom(store, dirId("test-dir"), "batch-progress", { persistId: "batch-progress" });
	const untouched = state.chatItem(store, "alice", "before the files", false);
	state.deliver(store, room.key, untouched);
	const first = state.attachmentView(store, { name: "first.bin", mime: "application/octet-stream", size: 100 });
	const second = state.attachmentView(store, {
		name: "second.bin",
		mime: "application/octet-stream",
		size: 200,
	});
	const files = state.chatItem(store, "alice", "two files", false, undefined, [first, second]);
	state.deliver(store, room.key, files);

	const beforeConv = state.getConv(store, room.key)!;
	const before = state.historyOf(store, room.key);
	let notifications = 0;
	const unsubscribe = store.subscribe(() => notifications++);
	state.updateAttachments(
		store,
		room.key,
		new Map([
			[first.id, { got: 64 }],
			[second.id, { got: 128 }],
		]),
	);
	unsubscribe();

	const afterConv = state.getConv(store, room.key)!;
	const after = state.historyOf(store, room.key);
	assert(notifications === 1, `one batch notified readers ${notifications} times`);
	assert(afterConv === beforeConv, "updating files replaced the conversation");
	assert(after !== before, "the changed history kept its old identity");
	assert(after[0] === before[0], "an untouched line was rebuilt");
	const changed = after[1];
	assert(changed.kind === "chat" && changed.attachments !== undefined, "the file line disappeared");
	assert(changed.attachments[0].got === 64, "the first file missed its progress");
	assert(changed.attachments[1].got === 128, "the second file missed its progress");
});

Deno.test("the viewer steps through conversation images in message order", () => {
	const room = state.ensureRoom(store, dirId("test-dir"), "viewer-order", { persistId: "viewer-order" });
	const first = state.attachmentView(store, { name: "first.png", mime: "image/png", size: 1 });
	const documentFile = state.attachmentView(store, { name: "notes.txt", mime: "text/plain", size: 1 });
	const second = state.attachmentView(store, { name: "second.jpg", mime: "image/jpeg", size: 1 });
	const video = state.attachmentView(store, { name: "clip.mp4", mime: "video/mp4", size: 1 });
	const third = state.attachmentView(store, { name: "third.gif", mime: "image/gif", size: 1 });
	state.deliver(store, room.key, state.chatItem(store, "alice", "standalone", false, undefined, [first]));
	state.deliver(
		store,
		room.key,
		state.chatItem(store, "alice", "mixed gallery", false, undefined, [documentFile, second, video, third]),
	);

	// A withdrawn line past the gallery: its picture leaves the walk the way it
	// left the log, so the arrows cannot step onto a message that is gone.
	const gone = state.chatItem(store, "alice", "taken back", false, undefined, [
		state.attachmentView(store, { name: "gone.png", mime: "image/png", size: 1 }),
	]);
	state.deliver(store, room.key, gone);
	state.updateItem(store, room.key, gone.id, { lineId: 77 });
	state.updateItem(store, room.key, gone.id, { withdrawn: true });

	state.openViewer(store, room.key, second.id);
	assert(
		state.stepViewer(store, "previous") === first,
		"Left did not cross from a gallery to the standalone image",
	);
	assert(state.stepViewer(store, "previous") === null, "Left wrapped past the first image");
	assert(state.viewedAttachment(store.get()) === first, "the viewer moved at its leading edge");
	assert(state.stepViewer(store, "next") === second, "Right did not return to the gallery image");
	assert(state.stepViewer(store, "next") === third, "Right did not skip non-image attachments");
	assert(state.stepViewer(store, "next") === null, "Right stepped onto a withdrawn line's picture");
	assert(state.viewedAttachment(store.get()) === third, "the viewer moved at its trailing edge");
	state.openViewer(store, room.key, gone.attachments?.[0]?.id ?? 0);
	assert(state.viewedAttachment(store.get()) === null, "a withdrawn picture stayed in the viewer");
	state.closeViewer(store);
});

Deno.test("a draft changing a line keeps hold of which line while it is emptied", () => {
	const room = state.ensureRoom(store, dirId("test-dir"), "changing-draft", { persistId: "changing-draft" });
	state.switchTo(store, room.key);
	const mine = state.chatItem(store, "me", "frist post", true);
	state.deliver(store, room.key, mine);
	state.startChange(store, mine.id, "frist post");
	assert(state.draftFor(store).changing === mine.id, "the draft did not take the line it is changing");
	assert(state.draftFor(store).text === "frist post", "the line's words did not reach the composer");
	// Selecting everything and retyping empties the box for a moment. A draft
	// dropped there would leave the words being retyped belonging to nothing,
	// and the next Enter would post them as a new message instead.
	state.setDraft(store, "");
	assert(state.draftFor(store).changing === mine.id, "emptying the box forgot which line was being changed");
	state.resumeDraft(store);
	assert(state.draftFor(store).changing === undefined, "cancelling left the line attached to the draft");
	assert(state.draftFor(store).text === "", "cancelling left words in the composer");
});

Deno.test("an authoritative withdrawal settles only the matching edit intent", () => {
	const room = state.ensureRoom(store, dirId("test-dir"), "withdrawal-reconciliation", {
		persistId: "withdrawal-reconciliation",
	});
	state.switchTo(store, room.key);
	const mine = state.chatItem(store, "me", "file caption", true);
	state.deliver(store, room.key, mine);
	state.updateItem(store, room.key, mine.id, { lineId: 91 });

	state.startRefile(store, mine.id, "file caption", []);
	state.setDraft(store, "");
	state.updateItem(store, room.key, mine.id, { withdrawn: true });
	assert(
		state.draftFor(store).changing === undefined,
		"the completed withdrawal left its edit intent active",
	);

	const another = state.chatItem(store, "me", "older line", true);
	state.deliver(store, room.key, another);
	state.updateItem(store, room.key, another.id, { lineId: 92 });
	state.startChange(store, another.id, "older line");
	state.setDraft(store, "new message after the race");
	state.updateItem(store, room.key, another.id, { withdrawn: true });
	assert(state.draftFor(store).changing === undefined, "a withdrawn target stayed attached to newer input");
	assert(
		state.draftFor(store).text === "new message after the race",
		"retiring the withdrawn target erased the reader's newer words",
	);
});

Deno.test("a message is unsent once it failed or nobody confirmed it", () => {
	assert(!isUnsent("sending"), "a line still going is not unsent");
	assert(!isUnsent(undefined), "a line that went is not unsent");
	assert(isUnsent("failed"), "a line that failed is unsent");
	assert(isUnsent("unconfirmed"), "a line nobody confirmed is drawn as unsent");
});

Deno.test("room history progress says what the membership actually learned", () => {
	const room = state.ensureRoom(store, dirId("test-dir-history-state"), "archive", { persistId: "archive" });
	assert(room.earlierHistory === "unasked", "a room invented a history answer before asking");
	state.setEarlierHistory(store, room.key, "loading");
	const loading = state.getConv(store, room.key);
	assert(loading?.type === "room" && loading.earlierHistory === "loading", "the history wait was not visible");
	state.setEarlierHistory(store, room.key, "empty");
	const empty = state.getConv(store, room.key);
	assert(empty?.type === "room" && empty.earlierHistory === "empty", "an empty answer stayed in progress");
});

Deno.test("a saved room remains distinct from its live membership", () => {
	const room = state.ensureRoom(store, dirId("membership-directory"), "saved-room", { persistId: "saved-room" });
	assert(room.membership.state === "joining", "a new room intent claimed a live membership");
	state.setRoomMembership(store, room.key, { state: "joined" });
	const joined = state.getConv(store, room.key);
	assert(
		joined?.type === "room" && joined.membership.state === "joined",
		"join was lost",
	);
	state.setRoomMembership(store, room.key, { state: "unavailable", issue: "" });
	const unavailable = state.getConv(store, room.key);
	assert(
		unavailable?.type === "room" && unavailable.membership.state === "unavailable",
		"a failed realization erased or stayed joined",
	);
	state.forgetConv(store, room.key);
});

Deno.test("a conversation keeps its scrollback bounded, and says what left", () => {
	// How much a room says is the room's own choice, and the log grew with it for
	// as long as the tab was open, copying the whole of itself on every line. What
	// leaves is the oldest, and it leaves saying so: a picture's object URL and
	// the capability its bytes come from are held elsewhere, and nothing else
	// would ever tell that side the line is gone.
	const dir = dirId("test-dir-scrollback");
	const room = state.ensureRoom(store, dir, "long-running", { persistId: "long-running" });
	state.switchTo(store, room.key);
	const dropped: number[] = [];
	store.onLinesDropped((key, gone) => {
		if (key === room.key) { for (const item of gone) dropped.push(item.id); }
	});

	const first = state.chatItem(store, "alice", "the first thing said", false);
	state.deliver(store, room.key, first);
	for (let at = 1; at < MAX_SCROLLBACK; at++) {
		state.deliver(store, room.key, state.chatItem(store, "alice", `line ${at}`, false));
	}
	const full = state.historyOf(store, room.key);
	assert(full.length === MAX_SCROLLBACK, `a full log holds ${full.length}`);
	const earlyLosses = dropped.length;
	assert(earlyLosses === 0, "a log at its bound dropped a line it could still hold");

	const newest = state.chatItem(store, "alice", "the newest thing said", false);
	state.deliver(store, room.key, newest);
	const after = state.historyOf(store, room.key);
	assert(after.length === MAX_SCROLLBACK, `one line past the bound left ${after.length}`);
	const left = [...dropped];
	assert(left.length === 1 && left[0] === first.id, `what left was ${JSON.stringify(left)}`);
	assert(
		after[after.length - 1]?.id === newest.id,
		"the newest line is not the one at the near end",
	);
	assert(
		!after.some((item) => item.id === first.id),
		"the oldest line is still in a log that passed its bound",
	);

	// Nobody is left holding a rule against a line nobody can scroll to.
	const anchored = state.unreadOf(store, room.key);
	if (anchored.kind === "unread" || anchored.kind === "rule-only") {
		assert(
			after.some((item) => item.id === anchored.from),
			"the unread rule hangs on a line that has left the log",
		);
	}
	store.onLinesDropped(() => {});
});

Deno.test("an ignored line does not count at the reader, and their own always does", () => {
	// One rule, three consumers, the log's draw filter, the unread count, and
	// the notification gates, and the half that once failed silently: a reader
	// whose own current name sits on their ignore list. Ignoring is about not
	// hearing somebody else, so their own lines stay heard however the list
	// reads; a stranger's under an ignored name is silent everywhere at once,
	// because a badge lighting for a line that will never draw teaches a reader
	// to stop trusting the badge.
	const { silencedByIgnore } = types;
	const ignored = new Set(["alice"]);
	const theirs = state.chatItem(store, "Alice", "from the other alice", false);
	const mine = state.chatItem(store, "Alice", "my own line", true);
	assert(silencedByIgnore(theirs, ignored), "a stranger's line under an ignored name is heard");
	assert(!silencedByIgnore(mine, ignored), "the reader's own line is silenced by their own ignore");
	assert(
		!silencedByIgnore(state.sysItem(store, "alice joined"), ignored),
		"a system line is silenced by an ignore",
	);

	// And the unread count follows the same answer. The conversation is not the
	// active one, so a counted line would light its badge.
	store.set({ ignored });
	const room = state.ensureRoom(store, dirId("test-dir"), "ignored-count", { persistId: "ignored-count" });
	state.switchTo(
		store,
		state.ensureRoom(store, dirId("test-dir"), "elsewhere", { persistId: "elsewhere" }).key,
	);
	state.deliver(store, room.key, state.chatItem(store, "Alice", "never drawn", false));
	assert(
		state.unreadOf(store, room.key).kind === "caught-up",
		"a line the reader will never see lit the unread badge",
	);
	state.deliver(store, room.key, state.chatItem(store, "Alice", "my own, echoed back", true));
	assert(
		state.unreadOf(store, room.key).kind === "unread",
		"the reader's own line stopped counting because their name is on their ignore list",
	);
	store.set({ ignored: new Set() });
});

Deno.test("clearing a conversation hands back what its lines were holding", () => {
	// /clear is the third way lines leave the log, and it has to leave through
	// the same door: the release seam that the scrollback trim and a closing
	// conversation use to give back object URLs, blob capabilities, and the
	// references governing our own lines.
	const room = state.ensureRoom(store, dirId("test-dir"), "clear-release", { persistId: "clear-release" });
	let released: readonly unknown[] = [];
	store.onLinesDropped((key, gone) => {
		if (key === room.key) released = gone;
	});
	state.deliver(store, room.key, state.chatItem(store, "alice", "one", false));
	state.deliver(store, room.key, state.chatItem(store, "alice", "two", false));
	state.clearHistory(store, room.key);
	assert(released.length === 2, `clearing did not hand its lines to the release seam: ${released.length}`);
	assert(state.historyOf(store, room.key).length === 0, "the history was not actually cleared");
});

Deno.test("forgetting a conversation hands its lines back, while it can still be found", () => {
	// Leaving a room and closing a direct line both drop the whole conversation,
	// and that is the third way lines leave. It goes through the same seam as
	// the other two, from inside the store rather than from each caller: an
	// invariant every caller has to remember is one caller away from being
	// wrong.
	//
	// It fires before the row goes, and that ordering is load-bearing. The side
	// that listens finds the session by asking the store which directory the
	// conversation was on, so a conversation deleted first is one whose lines
	// cannot be given back.
	const room = state.ensureRoom(store, dirId("test-dir"), "forget-release", { persistId: "forget-release" });
	let released: readonly unknown[] = [];
	let foundWhileReleasing = false;
	store.onLinesDropped((key, gone) => {
		if (key !== room.key) return;
		released = gone;
		foundWhileReleasing = state.getConv(store, key) !== null;
	});
	state.deliver(store, room.key, state.chatItem(store, "alice", "one", false));
	state.deliver(store, room.key, state.chatItem(store, "alice", "two", false));
	state.forgetConv(store, room.key);
	assert(released.length === 2, `forgetting did not hand its lines to the release seam: ${released.length}`);
	assert(foundWhileReleasing, "the conversation was already gone when its lines were handed back");
	assert(state.getConv(store, room.key) === null, "the conversation was not actually forgotten");
});

Deno.test("the last submitted line is recalled per conversation, including a command", () => {
	const room = state.ensureRoom(store, dirId("test-dir"), "recall-here", { persistId: "recall-here" });
	const other = state.ensureRoom(store, dirId("test-dir"), "recall-there", { persistId: "recall-there" });
	state.rememberLastSent(store, room.key, "/ignore alice");
	state.rememberLastSent(store, other.key, "hello");
	assert(state.lastSentFor(store, room.key) === "/ignore alice", "a command was not kept to recall");
	assert(state.lastSentFor(store, other.key) === "hello", "a later room overwrote the first");
	state.forgetConv(store, room.key);
	assert(state.lastSentFor(store, room.key) === undefined, "leaving a room kept its last line");
	assert(state.lastSentFor(store, other.key) === "hello", "forgetting one room forgot another");
});

Deno.test("a direct line is not opened with yourself", () => {
	const dir = dirId("self-dm");
	state.openDir(store, dir, "self-dm-route");
	state.patchDir(store, dir, { nick: "alice" });
	assert(state.isSelf(store, dir, "Alice"), "own nick is compared the way the directory grants it");
	assert(!state.isSelf(store, dir, "bo"), "somebody else counted as you");
	assert(
		state.restoreDm(store, dir, "alice", registrationId(1), "self-line", false) == null,
		"a restored line opened a conversation with yourself",
	);
	const other = state.restoreDm(store, dir, "bo", registrationId(2), "bo-line", false);
	assert(other !== null && other.type === "dm", "a line to somebody else was not opened");
});

Deno.test("error detail stacks without discarding the modal that opened it", () => {
	const store = new state.RoomsStore();
	const directory = dirId("stacked-directory");
	state.openDir(store, directory, "stacked-directory-route");
	state.openLayer(store, { kind: "directory", dir: directory, leaving: false });
	state.openLayer(store, { kind: "error", title: "What went wrong", text: "the complete refusal" });
	const drawn = (kind: "directory" | "error") => state.inFront(store.get().layers, kind);
	assert(drawn("directory"), "opening error detail discarded its underlying directory card");
	assert(drawn("error"), "the error detail did not open");
	state.closeLayer(store, "error");
	assert(drawn("directory") && !drawn("error"), "closing error detail did not return to its underlying card");
});

Deno.test("a direct row relays the rooms' word on who is away", () => {
	const dir = dirId("ocapn://abc.iroh");
	const other = dirId("ocapn://other.iroh");
	const room = (key: string, at: typeof dir) =>
		({ type: "room", dir: at, key }) as unknown as import("../../../../web/ui/state/chat/conversation.ts").Conv;
	const roster = (members: Record<string, { online: boolean; away: string }>) => new Map(Object.entries(members));
	const convs = new Map([
		// Away in one room, present in another: present wins, because a direct
		// line reaches the person and the person is at their desk.
		["a", room("a", dir)],
		["b", room("b", dir)],
		// The same nick on another directory is a different person.
		["c", room("c", other)],
	]);
	const members = new Map([
		["a", roster({ Bo: { online: true, away: "lunch" }, Cy: { online: true, away: "brb" } })],
		["b", roster({ Bo: { online: true, away: "" }, Dee: { online: false, away: "gone" } })],
		["c", roster({ Cy: { online: true, away: "" } })],
	]);
	const words = types.awayByPeer(convs, members);
	const elsewhere = new Map(members);
	types.awayByPeer(convs, elsewhere);
	assert(types.awayByPeer(convs, members) === words, "another page displaced the shared presence reading");
	assert(types.awayByPeer(new Map(), members).size === 0, "a departed room still answered for its peers");
	assert(types.awayOf(words, dir, "bo") === null, "present in one room did not beat away in another");
	assert(types.awayOf(words, dir, "BO") === null, "the nick was not matched the way dmable names are");
	assert(types.awayOf(words, dir, "cy") === "brb", "away everywhere online did not carry its reason");
	assert(types.awayOf(words, dir, "dee") === null, "an offline member's stale reason was relayed");
	assert(types.awayOf(words, other, "cy") === null, "a directory read another directory's roster");
});

Deno.test("room listings preserve exact local, foreign and bridge publication identity", () => {
	const dir = dirId("test-dir-entered-pub");
	state.openDir(store, dir, "test-dir-entered-pub-route");
	// Presentation preserves the directory's exact publication for every kind.
	state.setLiveRoom(store, dir, {
		id: "gen-1",
		name: "lobby",
		kind: "local",
		count: 1,
		origin: "",
		proof: "local",
		offers: "participant",
	});
	state.setLiveRoom(store, dir, {
		id: "gen-2",
		name: "annex",
		kind: "foreign",
		count: null,
		origin: "elsewhere",
		proof: "session",
		offers: "participant",
	});
	state.setLiveRoom(store, dir, {
		id: "gen-3",
		name: "network-channel",
		kind: "bridge",
		count: null,
		origin: "irc.example:6697",
		proof: "bridge",
		offers: "participant",
	});
	assert(
		store.get().dirs.get(dir)?.liveRooms.get("lobby")?.id === "gen-1",
		"a local listing lost its publication identity",
	);
	assert(
		store.get().dirs.get(dir)?.liveRooms.get("unlisted") == null,
		"an unlisted name was offered a publication",
	);
	// Bridge presentation follows the exact publication, independently of entry.
	assert(
		store.get().dirs.get(dir)?.liveRooms.get("annex")?.id === "gen-2",
		"a foreign room did not enter by its publication",
	);
	assert(
		store.get().dirs.get(dir)?.liveRooms.get("network-channel")?.id === "gen-3",
		"a bridge room did not enter by its publication",
	);
	assert(
		state.bridgedOrigin(store.get().dirs.get(dir), "gen-3") === "irc.example:6697",
		"the exact bridge publication lost its origin",
	);
	assert(
		state.bridgedOrigin(store.get().dirs.get(dir), "gen-2") === null,
		"a foreign publication was presented as an IRC bridge",
	);
	assert(
		state.bridgedOrigin(store.get().dirs.get(dir), undefined) === null,
		"a name-only room inherited IRC presentation",
	);
	state.forgetDir(store, dir);
});

Deno.test("files kept on a line being changed count toward the files it may hold", () => {
	const room = state.ensureRoom(store, dirId("test-dir"), "kept-files", { persistId: "kept-files" });
	store.set({ convs: new Map(store.get().convs).set(room.key, { ...room, grants: new Set(["files"]) }) });
	state.switchTo(store, room.key);
	const named = (name: string) => ({ name, mime: "text/plain", size: 1 });
	const kept = ["one", "two"].map((name) => state.attachmentView(store, named(name)));
	state.startRefile(store, 1, "", kept);
	const picked = Array.from({ length: MAX_MESSAGE_FILES }, (_, at) => new File(["x"], `${at}.txt`));
	addFiles(fakeHandle<RoomsTab>({ store }), picked);
	assertEquals(state.draftFor(store, room.key).files.length, MAX_MESSAGE_FILES - kept.length);
});

Deno.test("a paste attaches files, unless it also carries words of its own", () => {
	const picture = new File(["x"], "image.png");
	const pasted = (words: string, ...files: File[]) =>
		pastedFiles(fakeHandle<DataTransfer>({ files: fakeHandle<FileList>(files), getData: () => words }));
	assertEquals(pasted("", picture), [picture]);
	assertEquals(pasted("Total\t42\n", picture), []);
	const plan = new File(["x"], "the plan.txt");
	for (const words of ["the plan.txt", "/home/a/the plan.txt\n", "file:///home/a/the%20plan.txt\r\n"]) {
		assertEquals(pasted(words, plan), [plan]);
	}
});
