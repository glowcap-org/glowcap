// A join whose outcome is unknown waits for the person. The membership
// worker's report turns the room's composer press into Retry joining, the
// room's failure names that press, and pressing it asks the session to retry
// that one room's join over the workspace link, whatever the room's privacy,
// link, or seat.
import { dirId } from "../../../../web/ui/rust/directory_id.ts";
import "../../../support/match_media.ts";
import { createElement as h, isValidElement, type ReactNode } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { assert, assertEquals } from "@std/assert";
import { fakeHandle } from "../../../support/attached_link.ts";
import { snapshot, viewer } from "../../../support/viewer.ts";
import { initializeApplication } from "../../../support/application.ts";
import { composerRestoreAccess, composerRetryJoining } from "../../../../lib/text/controls.ts";
import { retryCountdown } from "../../../../lib/text/admission.ts";
import { RoomsError } from "../../../../lib/error_codes.ts";
import { rememberJoinRefusal } from "../../../../web/ui/state/joining/refused_joins.ts";
import {
	INVITATION_ENDED,
	JOIN_UNCERTAIN,
	NICK_NEEDED,
	NICK_TAKEN,
	NO_SUCH_ROOM,
} from "../../../../lib/generated/failure_codes.ts";
import { failureSaid, LocalRefusal, refusalText } from "../../../../lib/text/failure.ts";
import {
	recoveryLinkRevoked,
	recoveryLinkRevokedManaged,
	recoveryPrivateNeedsLink,
	recoveryRejoinByName,
	recoverySpentListed,
	recoveryUseCurrent,
} from "../../../../lib/text/conversation_card.ts";
import type { RoomInfo } from "../../../../lib/directory_publications.ts";
import { attributes, pressState } from "../../../support/markup.ts";
import type { AppActs } from "../../../../web/ui/state/app_acts.ts";
import type { SessionActs } from "../../../../web/ui/session/acts.ts";
import type { RoomIntent } from "../../../../web/ui/session/model.ts";
import { WritingProvider } from "../../../../web/ui/chat/writing.tsx";
import { AppActsProvider } from "../../../../web/ui/state/app_acts.ts";
import { SessionActsProvider } from "../../../../web/ui/session/acts.ts";
import { RoomsStoreProvider } from "../../../../web/ui/state/use_state.ts";
import {
	followStartedJoin,
	type StartedJoin,
	useComposerReconnect,
} from "../../../../web/ui/chat/composer/ComposerReconnect.tsx";
import { RoomRecovery } from "../../../../web/ui/cards/RoomRecovery.tsx";
import { CommitmentProvider } from "../../../../web/ui/behavior/commitment.tsx";
import { UnsavedForms } from "../../../../web/ui/state/view/unsaved_forms.ts";
import { changedRoomPresentation } from "../../../../web/ui/session/rooms/room_presentation.ts";
import { roomActs } from "../../../../web/ui/session/rooms/rooms.ts";
import { supervisionReport } from "../../../../web/ui/session/supervision_report.ts";
import { RoomsTab } from "../../../../web/ui/session/tab.ts";
import * as state from "../../../../web/ui/state/all.ts";
import { roomIssue } from "../../../../web/ui/state/chat/conversation.ts";
import { privateRoomPolicy } from "../../../../web/ui/state/rooms/room_policy.ts";
await initializeApplication();

const reason = "the membership admission's outcome is unknown";
const uncertain = {
	failures: [{
		target: { kind: "room", id: "general-id" },
		reason,
		stands: true,
		failure: { status: -12, reason, code: JOIN_UNCERTAIN, detail: reason },
	}],
};

/** A page holding room `general`, public with no seat or private by
 * invitation, and a session that records each join retry it is asked for. */
async function opened(invited: boolean, workspace: Record<string, unknown> = {}, row: Partial<RoomIntent> = {}) {
	const tab = new RoomsTab();
	const directory = dirId("directory");
	state.openDir(tab.store, directory, "127.0.0.1:1");
	const room = state.ensureRoom(tab.store, directory, "general", {
		persistId: "general-id",
	});
	const held = snapshot();
	held.intent.conversations.push({
		kind: "room",
		id: "general-id",
		directory: "directory",
		name: "general",
		access: "access",
		reconnect: "requested",
		standing: null,
		control: null,
		draft: "",
		...(invited ? { seat: "seat" } : {}),
		...row,
	});
	held.intent.directories.push({
		id: "directory",
		access: "directory-access",
		home: true,
		nick: "ada",
		nickAllocation: "exact",
		standing: null,
	});
	const retried: string[] = [];
	const session = viewer({
		...workspace,
		snapshot: () => Promise.resolve(held),
		retryMembership: (id: string) => {
			retried.push(id);
			return Promise.resolve();
		},
	});
	await session.readNow();
	if (invited) state.setRoomPolicy(tab.store, room.key, privateRoomPolicy());
	const journal: unknown[] = [];
	const report = supervisionReport(tab.store, (_source, error) => journal.push(error));
	const acts = fakeHandle<SessionActs>({
		recoverRoom: roomActs(tab, session).recoverRoom,
	});
	tab.store.set({ access: { status: "active", effective: { permissions: ["interactWorkspace"] } } });
	tab.store.api.getInitialState = tab.store.api.getState;
	const current = () => {
		const conv = state.getConv(tab.store, room.key);
		assert(conv?.type === "room");
		return conv;
	};
	/** Render `node` inside the page's providers and return its markup. */
	const render = (node: ReactNode) =>
		renderToStaticMarkup(
			h(
				RoomsStoreProvider,
				{ value: tab.store },
				h(
					AppActsProvider,
					{ value: fakeHandle<AppActs>({ toast() {} }) },
					h(
						SessionActsProvider,
						{ value: acts },
						h(CommitmentProvider, { unsavedForms: new UnsavedForms() }, node),
					),
				),
			),
		);
	/** The composer's send slot as the page shows it now. */
	const press = () => {
		const slot = { press: null as ReactNode, tall: true };
		function Slot() {
			const join = useComposerReconnect(current(), { current: null });
			slot.press = join.press;
			slot.tall = join.writing.tall;
			return h("div", null, join.press, join.wait);
		}
		const markup = render(h(WritingProvider, { conv: current() }, h(Slot)));
		const shown = slot.press;
		assert(isValidElement<{ onPress: () => void; busy: boolean }>(shown));
		return { markup, props: shown.props, tall: slot.tall };
	};
	const settled = async (count: number) => {
		for (let turn = 0; turn < 8 && retried.length < count; turn++) {
			await new Promise((resolve) => setTimeout(resolve, 0));
		}
	};
	const close = async () => {
		tab.store.dispose();
		await session.close();
	};
	const place = () => state.roomPlace(tab.store.get(), current());
	return { tab, room, session, retried, journal, report, current, place, render, press, settled, close };
}

Deno.test("a workspace outage keeps Retry joining until a fresh membership report arrives", async () => {
	const opening = await opened(false);
	try {
		opening.report(uncertain);
		for (let i = 0; i < 2; i++) opening.report({ sourceFailure: "Workspace access is paused", failures: [] });
		assertEquals(opening.current().membership.state, "unavailable");
		assert(opening.press().markup.includes(composerRetryJoining));
		opening.report(uncertain);
		assertEquals(opening.journal.length, 2, "the same failure is reported once across the gap");
		opening.report({ failures: [] });
		assertEquals(opening.current().membership.state, "joining");
	} finally {
		await opening.close();
	}
});

Deno.test("Retry joining after an unknown join outcome retries that room's join", async () => {
	const opening = await opened(false);
	try {
		opening.report(uncertain);
		assertEquals(opening.current().membership.state, "unavailable");
		assertEquals(roomIssue(opening.current()), failureSaid(JOIN_UNCERTAIN));
		assert(failureSaid(JOIN_UNCERTAIN).includes(composerRetryJoining), "the failure names the press");
		const { markup, props, tall } = opening.press();
		assert(!tall, "the message box folds for a join its reader has to press");
		assert(markup.includes(composerRetryJoining), markup);
		assertEquals(props.busy, false, "a join that waits for the person is not under way");
		props.onPress();
		await opening.settled(1);
		assertEquals(opening.retried, ["general-id"]);
		// The room card says the failure beside its press, not that the saved
		// link was revoked.
		const card = opening.render(h(RoomRecovery, { conv: opening.current(), blocked: false }));
		assert(card.includes(failureSaid(JOIN_UNCERTAIN)), card);
		assert(!card.includes(recoveryLinkRevoked), card);
	} finally {
		await opening.close();
	}
});

Deno.test("a seat lost with its connection keeps the message box while Rooms goes back in", async () => {
	const opening = await opened(false);
	try {
		assertEquals(opening.place(), "joining");
		opening.report(uncertain);
		opening.report({ failures: [] });
		assertEquals(opening.place(), "joining", "a cleared failure asks nothing of its reader");
	} finally {
		await opening.close();
	}
});

Deno.test("a wait on joining counts down beside each retry, which sends nothing until it ends", async () => {
	const opening = await opened(false);
	const wait = (room: string, ms: number) =>
		rememberJoinRefusal(
			opening.tab.store,
			opening.room.dir,
			room,
			new RoomsError("rate-limited", `retry-after-ms=${ms}; scope=join; owner=directory`),
		);
	try {
		opening.report(uncertain);
		const card = () => opening.render(h(RoomRecovery, { conv: opening.current(), blocked: false }));
		// Another room of the directory ran into the wait, so it is said there.
		wait("other", 60_000);
		assert(!opening.press().markup.includes(retryCountdown(60)));
		opening.press().props.onPress();
		await opening.settled(1);
		assertEquals(opening.retried, [], "the wait holds this room too");
		for (const markup of [opening.press().markup, card()]) {
			assert(markup.includes(retryCountdown(60)), markup);
			assert(markup.includes('aria-disabled="true"'), markup);
		}
		opening.tab.store.set({ actionRefusals: new Map() });
		wait("general", 1);
		await new Promise((resolve) => setTimeout(resolve, 5));
		assert(!opening.press().markup.includes("aria-disabled"), "the wait is over");
		opening.press().props.onPress();
		await opening.settled(1);
		assertEquals(opening.retried, ["general-id"]);
	} finally {
		await opening.close();
	}
});

Deno.test("a private room entered by invitation retries its unknown join", async () => {
	const opening = await opened(true);
	try {
		opening.report(uncertain);
		const room = opening.current();
		assert(room.held && room.linkToken == null, "a private room with no link");
		const { markup, props } = opening.press();
		assert(markup.includes(composerRetryJoining), markup);
		assert(!markup.includes(composerRestoreAccess), markup);
		props.onPress();
		await opening.settled(1);
		assertEquals(opening.retried, ["general-id"]);
		// The room card's recovery press takes the same retry, though the row
		// already asks to join.
		const card = opening.render(h(RoomRecovery, { conv: room, blocked: false }));
		assert(card.includes(composerRetryJoining), card);
		assert(!/id="convcardRecoverRoom"[^>]*disabled/.test(card), card);
		assert(card.includes(failureSaid(JOIN_UNCERTAIN)), card);
		assertEquals(opening.place(), "retry", "an unknown join waits for its reader");
		// The markup escapes the hint's apostrophe, so its first sentence stands
		// for it.
		assert(!card.includes(recoveryPrivateNeedsLink.split(".")[0]), card);
	} finally {
		await opening.close();
	}
});

Deno.test("a join its directory stopped for want of a name says so and offers the join again", async () => {
	const opening = await opened(false);
	try {
		opening.report({
			failures: [{
				target: { kind: "room", id: "general-id" },
				reason: NICK_NEEDED,
				stands: true,
				failure: { status: -12, reason: NICK_NEEDED, code: NICK_NEEDED, detail: "" },
			}],
		});
		const room = opening.current();
		assertEquals(room.membership.state, "unavailable", "nothing is under way");
		assertEquals(roomIssue(room), failureSaid(NICK_NEEDED));
		assertEquals(opening.place(), "join", "a missing name is no failure to retry");
		assertEquals(opening.press().props.busy, false, "nothing spins");
	} finally {
		await opening.close();
	}
});

Deno.test("a watcher whose name was refused is asked for another when they press Join", async () => {
	const opening = await opened(false);
	try {
		const { store } = opening.tab;
		state.setRoomMembership(store, opening.room.key, { state: "joined" });
		opening.report({
			failures: [{
				target: { kind: "room", id: "general-id" },
				reason: NICK_TAKEN,
				stands: true,
				failure: { status: -12, reason: NICK_TAKEN, code: NICK_TAKEN, detail: "" },
			}],
		});
		const joining = roomActs(opening.tab, opening.session).recoverRoom(opening.room.key, "");
		assertEquals(store.get().nameAsk?.why, failureSaid(NICK_TAKEN));
		store.get().nameAsk?.dismissed();
		assertEquals(await joining, refusalText(new LocalRefusal("name-needed")));
		assertEquals(opening.retried, [], "the refused name is not sent again");
	} finally {
		await opening.close();
	}
});

Deno.test("a directory that refused its reader's name says so in its rooms, which offer the join again", async () => {
	const opening = await opened(false);
	try {
		opening.report({
			failures: [{
				target: { kind: "directory", id: "directory" },
				reason: NICK_TAKEN,
				stands: true,
				failure: { status: -12, reason: NICK_TAKEN, code: NICK_TAKEN, detail: "" },
			}],
		});
		const room = opening.current();
		assertEquals(room.membership.state, "unavailable", "nothing is under way");
		assertEquals(roomIssue(room), failureSaid(NICK_TAKEN));
		assertEquals(opening.press().props.busy, false, "nothing spins");
		assertEquals(
			opening.tab.store.get().dirs.get(room.dir)?.statusText,
			failureSaid(NICK_TAKEN),
			"the directory is not said to be out of reach",
		);
	} finally {
		await opening.close();
	}
});

Deno.test("a private room gone from where it was asks for a new link", async () => {
	const opening = await opened(true);
	try {
		opening.report({
			failures: [{
				target: { kind: "room", id: "general-id" },
				reason: NO_SUCH_ROOM,
				stands: true,
				failure: { status: -12, reason: NO_SUCH_ROOM, code: NO_SUCH_ROOM, detail: "" },
			}],
		});
		assertEquals(opening.place(), "access", "joining again would find nothing");
		const { markup, props } = opening.press();
		assert(markup.includes(composerRestoreAccess), markup);
		assertEquals(props.busy, false, "nothing spins");
	} finally {
		await opening.close();
	}
});

Deno.test("a retry that ends unknown again offers the press again", async () => {
	const opening = await opened(false);
	try {
		let started: StartedJoin | null = null;
		/** The composer's started join after the page takes a report. */
		const follow = () => {
			const room = opening.current();
			started = followStartedJoin(
				started,
				room.key,
				opening.place() === "joining",
				false,
				roomIssue(room),
			);
		};
		for (const round of [1, 2]) {
			opening.report(uncertain);
			follow();
			assertEquals(opening.journal.length, round, "each unknown outcome reaches the journal");
			assertEquals(started, null, "the press is free once the retry ends unknown");
			const { props } = opening.press();
			assertEquals(props.busy, false);
			props.onPress();
			await opening.settled(round);
			started = { room: opening.room.key, issue: roomIssue(opening.current()), seen: false };
			// The session reports the retry under way as it begins.
			opening.report({ failures: [] });
			assertEquals(opening.current().membership.state, "joining");
			follow();
			assertEquals(started, {
				room: opening.room.key,
				issue: failureSaid(JOIN_UNCERTAIN),
				seen: true,
			}, "the press follows the join");
		}
		assertEquals(opening.retried, ["general-id", "general-id"]);
	} finally {
		await opening.close();
	}
});

Deno.test("a join from an ended membership frees the press when its outcome is unknown", async () => {
	const opening = await opened(false);
	try {
		const { key } = opening.room;
		state.setRoomMembership(opening.tab.store, key, { state: "unavailable", issue: "Membership ended" });
		const pressed: StartedJoin = { room: key, issue: roomIssue(opening.current()), seen: false };
		const follow = () => {
			const room = opening.current();
			const joining = opening.place() === "joining";
			return followStartedJoin(pressed, key, joining, false, roomIssue(room));
		};
		assertEquals(follow(), pressed, "the join has not answered");
		// The join ran and ended before the page read a report of it.
		opening.report(uncertain);
		assertEquals(follow(), null, "the press is free to join again");
	} finally {
		await opening.close();
	}
});

Deno.test("a retried join on a spent invitation says to ask for a new one", async () => {
	const opening = await opened(true);
	const spent = "invitation-ended: this room invitation has ended";
	try {
		opening.report(uncertain);
		opening.press().props.onPress();
		await opening.settled(1);
		opening.report({
			failures: [{
				target: { kind: "room", id: "general-id" },
				reason: spent,
				stands: true,
				failure: { status: -12, reason: spent, code: INVITATION_ENDED, detail: spent },
			}],
		});
		const room = opening.current();
		assertEquals(room.membership.state, "unavailable", "the join is not under way");
		assertEquals(roomIssue(room), failureSaid(INVITATION_ENDED));
		assert(failureSaid(INVITATION_ENDED).includes("new one"), "the words say what to do next");
		assertEquals(opening.place(), "access", "the room offers no retry of a spent invitation");
		// The composer offers Restore access, which opens the room card, and
		// nothing waits.
		const { markup, props } = opening.press();
		assert(markup.includes(composerRestoreAccess), markup);
		assertEquals(props.busy, false, "a spent invitation is not a join under way");
		// The card says what happened and takes a new link, with nothing busy.
		const card = opening.render(h(RoomRecovery, { conv: room, blocked: false }));
		assert(card.includes(failureSaid(INVITATION_ENDED)), card);
		assert(!card.includes(recoveryPrivateNeedsLink.split(".")[0]), card);
		assert(!card.includes(composerRetryJoining), card);
		assert(card.includes(recoveryUseCurrent), card);
		assert(!attributes(card, "convcardRecoveryLink").has("disabled"), "the link field takes a new link");
		assertEquals(pressState(card, "convcardRecoverRoom"), "disabled", "until a link is typed");
		// The failure clearing leaves the room to its join again.
		opening.report({ failures: [] });
		assertEquals(opening.current().membership.state, "joining");
	} finally {
		await opening.close();
	}
});

Deno.test("a room whose link was revoked asks for a new one after a reload, before its access is heard", async () => {
	for (const [control, said] of [[null, recoveryLinkRevoked], ["1.9", recoveryLinkRevokedManaged]] as const) {
		const opening = await opened(false, {}, { access: null, reconnect: "manual", control });
		try {
			const [row] = opening.session.current?.intent.conversations ?? [];
			assert(row?.kind === "room");
			const shown = changedRoomPresentation(opening.current(), row, null, false);
			assert(shown != null, "the saved row says the room has no way in");
			state.put(opening.tab.store, shown);
			state.setRoomMembership(opening.tab.store, opening.room.key, { state: "unavailable", issue: "" });
			assertEquals(opening.current().policyHeard, false, "the page has not heard that the room is private");
			assertEquals(opening.place(), "access");
			const card = opening.render(h(RoomRecovery, { conv: opening.current(), blocked: false }));
			assert(card.includes(said), card);
			assert(!card.includes(recoveryRejoinByName), card);
			assert(card.includes("convcardRecoveryLink"), card);
		} finally {
			await opening.close();
		}
	}
});

Deno.test("a spent invitation has one way on: by name when the directory lists the name, by a new link otherwise", async () => {
	const listing = (offers: RoomInfo["offers"], id = "publication"): RoomInfo => ({
		id,
		name: "general",
		kind: "local",
		count: 1,
		origin: "",
		proof: "local",
		offers,
	});
	let named: RoomInfo[] = [];
	const intents: string[] = [];
	const opening = await opened(false, {
		directoryReader: (id: string) => {
			assertEquals(id, "directory");
			return Promise.resolve({ namedRooms: () => Promise.resolve(named), free() {} });
		},
		prepareAcquisition: (_revision: string, _imports: string, _releases: string, intent: string) => {
			intents.push(intent);
			return Promise.reject(new Error("stopped after the row was written"));
		},
	});
	const spent = "invitation-ended: this room invitation has ended";
	const recover = roomActs(opening.tab, opening.session).recoverRoom;
	const card = () => opening.render(h(RoomRecovery, { conv: opening.current(), blocked: false }));
	try {
		opening.report({
			failures: [{
				target: { kind: "room", id: "general-id" },
				reason: spent,
				stands: true,
				failure: { status: -12, reason: spent, code: INVITATION_ENDED, detail: spent },
			}],
		});
		// Not listed: the card takes a new link and offers no press that does nothing.
		let shown = card();
		assert(shown.includes(failureSaid(INVITATION_ENDED)), shown);
		assert(shown.includes(recoveryUseCurrent) && !shown.includes(recoveryRejoinByName), shown);
		assertEquals(pressState(shown, "convcardRecoverRoom"), "disabled", "until a link is typed");
		assertEquals(await recover(opening.room.key, ""), refusalText(new LocalRefusal("needs-invitation")));
		// Listed for invitation only: still a new link.
		state.setLiveRoom(opening.tab.store, opening.room.dir, listing(null));
		assert(card().includes(recoveryUseCurrent), "a listing that needs an invitation is no way in by name");
		named = [listing(null)];
		assertEquals(await recover(opening.room.key, ""), refusalText(new LocalRefusal("needs-invitation")));
		named = [listing("participant"), listing("participant", "other")];
		assertEquals(await recover(opening.room.key, ""), refusalText(new LocalRefusal("name-ambiguous")));
		assertEquals(intents, [], "a refused press changes nothing");
		// Listed and open: one press, by name, and it rewrites the row's entrance.
		state.setLiveRoom(opening.tab.store, opening.room.dir, listing("participant"));
		shown = card();
		assert(shown.includes(recoverySpentListed) && shown.includes(recoveryRejoinByName), shown);
		assert(!shown.includes("convcardRecoveryLink") && !shown.includes(recoveryUseCurrent), shown);
		assert(pressState(shown, "convcardRecoverRoom") !== "disabled", shown);
		named = [listing("participant")];
		await recover(opening.room.key, "");
		assertEquals(intents.length, 1);
		const row = JSON.parse(intents[0]).conversations[0];
		assertEquals(
			[row.access, row.accepted, row.publicEntry, row.publication, row.reconnect],
			[null, undefined, { access: "directory-access" }, "publication", "requested"],
		);
	} finally {
		await opening.close();
	}
});
