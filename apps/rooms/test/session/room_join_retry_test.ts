// A join whose outcome is unknown waits for the person. The membership
// worker's report turns the room's composer press into Retry joining, the
// room's failure names that press, and pressing it asks the session to retry
// that one room's join over the workspace link, whatever the room's privacy,
// link, or seat.
import "../support/match_media.ts";
import { createElement as h, isValidElement, type ReactNode } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { assert, assertEquals } from "@std/assert";
import { fakeHandle } from "../support/managed_link.ts";
import { snapshot, viewer } from "../support/managed_viewer.ts";
import { initializeApplication } from "../support/application.ts";
import { composerRestoreAccess, composerRetryJoining } from "../../lib/text/controls.ts";
import { INVITATION_ENDED, JOIN_UNCERTAIN } from "../../lib/failure_data.ts";
import type { RoomInfo } from "../../lib/directory_publications.ts";
import { failureSaid } from "../../lib/text/failure.ts";
import {
	recoveryInvitationEndedListed,
	recoveryInvitationEndedUnheard,
	recoveryLinkLabel,
	recoveryLinkRevoked,
	recoveryNewInvitationArrives,
	recoveryPrivateNeedsLink,
	recoveryRejoinByName,
	recoveryRestoring,
	recoveryRetrySaved,
	recoveryUseCurrent,
	roomRecoveryTitle,
} from "../../lib/text/settings.ts";
import { attributes, pressState } from "../support/markup.ts";
import type { RoomsBrowserController } from "../../web/ui/controller/browser.ts";
import type { RoomsSessionController } from "../../web/ui/controller/session.ts";
import { RoomsBrowserProvider } from "../../web/ui/controller/browser.ts";
import { RoomsSessionProvider } from "../../web/ui/controller/session.ts";
import { RoomsProjectionProvider } from "../../web/ui/hooks.ts";
import { useComposerReconnect } from "../../web/ui/panes/ComposerReconnect.tsx";
import { RoomRecovery } from "../../web/ui/cards/RoomRecovery.tsx";
import { CommitmentProvider } from "../../web/ui/commitment.tsx";
import { managedRoomActions } from "../../web/ui/session/managed/rooms.ts";
import { membershipStatus } from "../../web/ui/session/managed/membership_status.ts";
import type { MembershipState } from "../../web/ui/session/managed/membership_answers.ts";
import { RoomsPage } from "../../web/ui/page.ts";
import * as store from "../../web/ui/store.ts";
import { dirId } from "../../web/ui/directory.ts";
import { openRoomPolicy, privateRoomPolicy } from "../../web/ui/room_policy.ts";
import { directoryRetryNotYours, roomRecoveryNotYours } from "../../lib/text/conversation.ts";
import { REGISTRATION_UNCERTAIN } from "../../lib/failure_data.ts";
import { dirStatusSaid } from "../../web/ui/text.ts";
await initializeApplication();

const reason = "the membership admission's outcome is unknown";
const spentReason = "invitation-ended: this room invitation has ended";
const spentReport = {
	failures: [{
		target: { kind: "room", id: "general-id" },
		reason: spentReason,
		failure: { status: -12, reason: spentReason, code: INVITATION_ENDED, detail: spentReason },
	}],
};
const listedGeneral: RoomInfo = {
	id: "general-listing",
	name: "general",
	kind: "local",
	count: 1,
	origin: "",
	proof: "local",
	offers: "participant",
};
const uncertain = {
	failures: [{
		target: { kind: "room", id: "general-id" },
		reason,
		failure: { status: -12, reason, code: JOIN_UNCERTAIN, detail: reason },
	}],
};

/** A page holding room `general`, public with no seat or private by
 * invitation, and a session that records each join retry it is asked for. */
async function opened(invited: boolean) {
	const page = new RoomsPage();
	const directory = dirId("directory");
	store.openDir(page.projection, directory, "127.0.0.1:1");
	// The row asks to join, as its saved row below does.
	const room = store.ensureRoom(page.projection, directory, "general", {
		persistId: "general-id",
		reconnect: "requested",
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
	});
	const retried: string[] = [];
	const session = viewer({
		snapshot: () => Promise.resolve(held),
		// Each retry takes the next generation, as the session's do.
		retryMembership: (id: string) => {
			retried.push(id);
			return Promise.resolve(retried.length);
		},
	});
	await session.readNow();
	if (invited) store.setRoomPolicy(page.projection, room.key, privateRoomPolicy());
	const journal: unknown[] = [];
	const report = membershipStatus(page.projection, (_source, error) => journal.push(error), session.memberships);
	const controller = fakeHandle<RoomsSessionController>({
		recoverRoom: managedRoomActions(page, session).recoverRoom,
	});
	// The reader's link can act in the session, so the presses are theirs.
	const permit = (permissions: "interactWorkspace"[]) =>
		page.projection.set({ managedAccess: { status: "active", effective: { permissions } } });
	permit(["interactWorkspace"]);
	page.projection.api.getInitialState = page.projection.api.getState;
	const current = () => {
		const conv = store.getConv(page.projection, room.key);
		assert(conv?.type === "room");
		return conv;
	};
	/** Render `node` inside the page's providers and return its markup. */
	const render = (node: ReactNode) =>
		renderToStaticMarkup(
			h(
				RoomsProjectionProvider,
				{ value: page.projection },
				h(
					RoomsBrowserProvider,
					{ value: fakeHandle<RoomsBrowserController>({ toast() {} }) },
					h(RoomsSessionProvider, { value: controller }, h(CommitmentProvider, null, node)),
				),
			),
		);
	/** The composer's send slot as the page shows it now. */
	const press = () => {
		const slot: { press: ReactNode } = { press: null };
		function Slot() {
			slot.press = useComposerReconnect(current(), "ada", true, { current: null });
			return slot.press;
		}
		const markup = render(h(Slot));
		const shown = slot.press;
		assert(isValidElement<{ onPress: () => void; busy: boolean }>(shown));
		return { markup, props: shown.props };
	};
	/** The room card's markup now, and its press. The card is drawn inside a
	 * component of the test's, so its press is the one a person clicks. */
	const card = () => {
		let click: (() => void) | null = null;
		function Card() {
			const drawn = RoomRecovery({ conv: current(), blocked: false });
			click = pressOf(drawn, "convcardRecoverRoom");
			return drawn;
		}
		const markup = render(h(Card));
		return { markup, press: () => click?.() };
	};
	/** Wait for the `count`th retry and the session's taking of it. */
	const settled = async (count: number) => {
		for (let turn = 0; turn < 8 && retried.length < count; turn++) {
			await new Promise((resolve) => setTimeout(resolve, 0));
		}
		await new Promise((resolve) => setTimeout(resolve, 0));
	};
	/** The report that answers the room's latest retry, holding `state`'s
	 * outcome. */
	const answer = async (state: MembershipState) => {
		report({ ...state, answered: { "general-id": retried.length } });
		for (let turn = 0; turn < 4; turn++) await new Promise((resolve) => setTimeout(resolve, 0));
	};
	const close = async () => {
		page.projection.dispose();
		await session.close();
	};
	return { page, room, retried, journal, report, answer, current, render, press, card, settled, close, permit };
}

/** The click handler of the element `id` in `node`'s tree, or null. */
function pressOf(node: ReactNode, id: string): (() => void) | null {
	if (!isValidElement<{ id?: string; onClick?: () => void; children?: ReactNode }>(node)) {
		if (!Array.isArray(node)) return null;
		for (const child of node) {
			const found = pressOf(child, id);
			if (found != null) return found;
		}
		return null;
	}
	if (node.props.id === id && node.props.onClick != null) return node.props.onClick;
	return pressOf(node.props.children, id);
}

Deno.test("Retry joining after an unknown join outcome retries that room's join", async () => {
	const opening = await opened(false);
	try {
		opening.report(uncertain);
		assertEquals(opening.current().membership, "unavailable");
		assertEquals(opening.current().membershipWait, JOIN_UNCERTAIN);
		assertEquals(opening.current().membershipIssue, failureSaid(JOIN_UNCERTAIN));
		assert(failureSaid(JOIN_UNCERTAIN).includes(composerRetryJoining), "the failure names the press");
		// The room card says the failure beside its press, not that the saved
		// link was revoked.
		const card = opening.render(h(RoomRecovery, { conv: opening.current(), blocked: false }));
		assert(card.includes(failureSaid(JOIN_UNCERTAIN)), card);
		assert(!card.includes(recoveryLinkRevoked), card);
		const { markup, props } = opening.press();
		assert(markup.includes(composerRetryJoining), markup);
		assertEquals(props.busy, false, "a join that waits for the person is not under way");
		props.onPress();
		await opening.settled(1);
		assertEquals(opening.retried, ["general-id"]);
		// Only the session's report moves the room off its wait. A retry that
		// ends unknown again is answered by a report that still names the
		// room, so the press is offered again.
		await opening.answer(uncertain);
		assertEquals(opening.current().membershipWait, JOIN_UNCERTAIN);
		assert(opening.press().markup.includes(composerRetryJoining), "the press is offered again");
		// A taken retry is answered with the join under way, so the card offers
		// no second retry.
		opening.press().props.onPress();
		await opening.settled(2);
		await opening.answer({ failures: [] });
		assertEquals(opening.current().membership, "joining");
		const taken = opening.render(h(RoomRecovery, { conv: opening.current(), blocked: false }));
		assert(!taken.includes(composerRetryJoining), taken);
		assertEquals(pressState(taken, "convcardRecoverRoom"), "busy");
		// The marked failure decides the wait. The same words as plain text do not.
		store.setRoomMembership(opening.page.projection, opening.room.key, "unavailable", failureSaid(JOIN_UNCERTAIN));
		assert(!store.roomJoinUncertain(opening.current()), "words decide no state");
	} finally {
		await opening.close();
	}
});

// The session reports the retry it has taken until it answers it, so a page
// that never pressed, such as an attached one or the same page after a
// reload, shows the press busy and sends no second retry.
Deno.test("a retry the session reports under way keeps Retry joining busy on every page", async () => {
	const opening = await opened(false);
	try {
		opening.report({ ...uncertain, retrying: ["general-id"] });
		const card = () => opening.render(h(RoomRecovery, { conv: opening.current(), blocked: false }));
		assertEquals(opening.press().props.busy, true, "the composer's press is busy");
		assertEquals(pressState(card(), "convcardRecoverRoom"), "busy");
		opening.press().props.onPress();
		await opening.settled(1);
		assertEquals(opening.retried, [], "a retry under way is not sent again");
		opening.report(uncertain);
		assertEquals(opening.press().props.busy, false, "the answer gives the press back");
		assertEquals(pressState(card(), "convcardRecoverRoom"), "offered");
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
		await opening.answer(uncertain);
		// The room card's recovery press takes the same retry, though the row
		// already asks to join.
		const card = opening.render(h(RoomRecovery, { conv: room, blocked: false }));
		assert(card.includes(composerRetryJoining), card);
		assert(!/id="convcardRecoverRoom"[^>]*disabled/.test(card), card);
		assert(card.includes(failureSaid(JOIN_UNCERTAIN)), card);
		// The markup escapes the hint's apostrophe, so its first sentence stands
		// for it.
		assert(!card.includes(recoveryPrivateNeedsLink.split(".")[0]), card);
	} finally {
		await opening.close();
	}
});

// A press asks the session, and it stays busy from the press until the
// report that answers it: past the session taking the retry, and past a
// report that answers nothing. The composer and the room card share it, so a
// press in either is busy in both. The session answers once the join has
// settled, so the answer settles the press with the outcome: the unknown
// outcome again offers the press, and a join that settled holds nothing.
for (const where of ["composer", "card"] as const) {
	for (const outcome of ["again", "taken"] as const) {
		Deno.test(`a ${where} press waits for the session's answer, ${outcome}`, async () => {
			const opening = await opened(false);
			const states = () => {
				const card = opening.card().markup;
				return [pressState(opening.press().markup, "roomReconnect"), pressState(card, "convcardRecoverRoom")];
			};
			try {
				opening.report(uncertain);
				assertEquals(states(), ["offered", "offered"], "an unknown outcome waits for the person");
				if (where === "composer") opening.press().props.onPress();
				else opening.card().press();
				assertEquals(states(), ["busy", "busy"], "the press is busy at once, in both places");
				await opening.settled(1);
				assertEquals(opening.retried, ["general-id"]);
				assertEquals(states(), ["busy", "busy"], "the session taking the retry is not its answer");
				opening.report(uncertain);
				assertEquals(states(), ["busy", "busy"], "nor is a report that answers no retry");
				if (outcome === "again") {
					await opening.answer(uncertain);
					assertEquals(states(), ["offered", "offered"], "the answer offers the press again");
					assert(opening.press().markup.includes(composerRetryJoining));
				} else {
					await opening.answer({ failures: [] });
					assertEquals(opening.page.projection.get().membershipBusy.size, 0, "the answer ends the press");
					assertEquals(opening.current().membershipWait, undefined, "the join waits on nobody");
				}
			} finally {
				await opening.close();
			}
		});
	}
}

Deno.test("a retried join on a spent invitation says to ask for a new one", async () => {
	const opening = await opened(true);
	const spent = "invitation-ended: this room invitation has ended";
	try {
		opening.report(uncertain);
		opening.press().props.onPress();
		await opening.settled(1);
		await opening.answer({
			failures: [{
				target: { kind: "room", id: "general-id" },
				reason: spent,
				failure: { status: -12, reason: spent, code: INVITATION_ENDED, detail: spent },
			}],
		});
		const room = opening.current();
		assertEquals(room.membership, "unavailable", "the join is not under way");
		assertEquals(room.membershipIssue, failureSaid(INVITATION_ENDED));
		assert(failureSaid(INVITATION_ENDED).includes("new one"), "the words say what to do next");
		assert(!store.roomJoinUncertain(room), "the room offers no retry of a spent invitation");
		// The composer offers what the card does, restoring access, and nothing
		// waits.
		const { markup, props } = opening.press();
		assert(markup.includes(composerRestoreAccess), markup);
		assertEquals(props.busy, false, "a spent invitation is not a join under way");
		// The card says what happened and takes a new link, with nothing busy.
		const card = opening.render(h(RoomRecovery, { conv: room, blocked: false }));
		assert(card.includes(failureSaid(INVITATION_ENDED)), card);
		assert(!card.includes(recoveryPrivateNeedsLink.split(".")[0]), card);
		assert(!card.includes(composerRetryJoining) && !card.includes(recoveryRestoring), card);
		// The card is the access the composer named. Its field takes what a
		// person can paste, a room link, and it says where a new invitation
		// appears.
		assert(card.includes(roomRecoveryTitle) && roomRecoveryTitle.startsWith("Restore"), card);
		assert(composerRestoreAccess.startsWith("Restore"), "the composer names the card's action");
		assert(card.includes(recoveryUseCurrent) && card.includes(recoveryLinkLabel), card);
		assert(card.includes(recoveryNewInvitationArrives), card);
		assert(!/invitation/i.test(markup), "no composer label promises an invitation path");
		// A public room whose directory's listing is not yet read waits for it,
		// with one thing to say and nothing to take.
		const unheard = opening.render(h(RoomRecovery, { conv: { ...room, held: false }, blocked: false }));
		assert(unheard.includes(recoveryInvitationEndedUnheard), unheard);
		assert(!unheard.includes("convcardRecoveryLink"), unheard);
		assert(!unheard.includes(recoveryNewInvitationArrives), unheard);
		assertEquals(pressState(unheard, "convcardRecoverRoom"), "disabled", unheard);
		// Once the listing is read, a room it does not list takes a link, and
		// one it offers an entry is reached by its name.
		store.resetDirectoryDiscovery(opening.page.projection, room.dir, [], []);
		const secret = opening.render(h(RoomRecovery, { conv: { ...room, held: false }, blocked: false }));
		assert(!secret.includes(recoveryRejoinByName), secret);
		assert(secret.includes("convcardRecoveryLink"), secret);
		store.resetDirectoryDiscovery(opening.page.projection, room.dir, [listedGeneral], []);
		const open = opening.render(h(RoomRecovery, { conv: { ...room, held: false }, blocked: false }));
		assert(open.includes(recoveryRejoinByName), open);
		assertEquals(pressState(open, "convcardRecoverRoom"), "offered", open);
		assert(!open.includes("convcardRecoveryLink"), open);
		// A listed room says one next step, the press beneath it.
		assert(open.includes(recoveryInvitationEndedListed), open);
		assert(recoveryInvitationEndedListed.includes(recoveryRejoinByName), "the words name the press");
		assert(!open.includes(recoveryNewInvitationArrives), open);
		const askAgain = failureSaid(INVITATION_ENDED).split(". ")[1];
		assert(askAgain != null && askAgain !== "" && !open.includes(askAgain), open);
		assert(!attributes(card, "convcardRecoveryLink").has("disabled"), "the link field takes a new link");
		assertEquals(pressState(card, "convcardRecoverRoom"), "disabled", "until a link is typed");
		// The composer names the card's act for a listed room, and takes it.
		store.setRoomPolicy(opening.page.projection, opening.room.key, openRoomPolicy());
		const listed = opening.press();
		assert(listed.markup.includes(recoveryRejoinByName), listed.markup);
		assert(!listed.markup.includes(composerRestoreAccess), listed.markup);
		store.setRoomPolicy(opening.page.projection, opening.room.key, privateRoomPolicy());
		// A saved link is the spent invitation's own access, so the empty press
		// stays disabled rather than retrying it.
		const saved = opening.render(h(RoomRecovery, { conv: { ...room, linkToken: "saved" }, blocked: false }));
		assertEquals(pressState(saved, "convcardRecoverRoom"), "disabled", saved);
		assert(!saved.includes(recoveryRetrySaved), saved);
		// The failure clearing leaves the room to its join again.
		opening.report({ failures: [] });
		assertEquals(opening.current().membership, "joining");
	} finally {
		await opening.close();
	}
});

/** `text` as rendered markup spells it. */
const markup = (text: string) => text.replaceAll("'", "&#x27;");
// A reader whose link cannot act in the session is told what happened and who
// can act, and is shown no press or link field. A room and a directory both
// say it in those words.
Deno.test("a reader whose link can't act is told who can, with no press", async () => {
	const opening = await opened(false);
	try {
		opening.permit([]);
		for (const [code, report] of [[JOIN_UNCERTAIN, uncertain], [INVITATION_ENDED, spentReport]] as const) {
			opening.report(report);
			const card = opening.render(h(RoomRecovery, { conv: opening.current(), blocked: false }));
			assert(card.includes(markup(failureSaid(code, roomRecoveryNotYours))), card);
			assert(!card.includes("convcardRecoverRoom") && !card.includes("convcardRecoveryLink"), card);
			opening.report({ failures: [] });
		}
		const card = opening.render(h(RoomRecovery, { conv: opening.current(), blocked: false }));
		assert(card.includes(markup(roomRecoveryNotYours)) && !card.includes("convcardRecoverRoom"), card);
		const directory = {
			session: "disconnected" as const,
			statusText: failureSaid(REGISTRATION_UNCERTAIN),
			registrationUncertain: true as const,
		};
		assertEquals(dirStatusSaid(directory, true), failureSaid(REGISTRATION_UNCERTAIN));
		assertEquals(dirStatusSaid(directory, false), failureSaid(REGISTRATION_UNCERTAIN, directoryRetryNotYours));
	} finally {
		await opening.close();
	}
});
