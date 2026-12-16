// A room restored after a reload whose invitation was spent comes back by
// the listing its directory holds. While that listing is unread the card
// waits for it. Once it is read, a room it offers an entry to takes Rejoin by
// name at once, and pressing it gives the row the listing as its entrance, so
// the room's membership starts again through its name and the row keeps its
// history. A room it does not list asks for a new invitation or link. While
// the directory is disconnected its listing cannot arrive, so the card says
// so and offers to connect it.
import "../support/match_media.ts";
import { createElement as h, isValidElement, type ReactNode } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { assert, assertEquals } from "@std/assert";
import { fakeHandle, linkedWorkspace } from "../support/managed_link.ts";
import { snapshot, viewer } from "../support/managed_viewer.ts";
import { initializeApplication } from "../support/application.ts";
import { INVITATION_ENDED } from "../../lib/failure_data.ts";
import type { RoomInfo } from "../../lib/directory_publications.ts";
import {
	recoveryInvitationEndedAway,
	recoveryInvitationEndedUnheard,
	recoveryNewInvitationArrives,
	recoveryRejoinByName,
} from "../../lib/text/settings.ts";
import type { RoomsBrowserController } from "../../web/ui/controller/browser.ts";
import type { RoomsSessionController } from "../../web/ui/controller/session.ts";
import { RoomsBrowserProvider } from "../../web/ui/controller/browser.ts";
import { RoomsSessionProvider } from "../../web/ui/controller/session.ts";
import { RoomsProjectionProvider } from "../../web/ui/hooks.ts";
import { RoomRecovery } from "../../web/ui/cards/RoomRecovery.tsx";
import { CommitmentProvider } from "../../web/ui/commitment.tsx";
import { managedRoomActions } from "../../web/ui/session/managed/rooms.ts";
import { membershipStatus } from "../../web/ui/session/managed/membership_status.ts";
import { ManagedProjection } from "../../web/ui/session/managed/projection.ts";
import { presentationFiles } from "../../web/ui/session/managed/files.ts";
import type { RoomIntent } from "../../web/ui/session/managed/model.ts";
import { RoomsPage } from "../../web/ui/page.ts";
import * as store from "../../web/ui/store.ts";
import { directoryName } from "../../web/ui/text.ts";
import type { DirId, DirView } from "../../web/ui/directory.ts";
import { directoryRetry } from "../../lib/text/conversation.ts";
await initializeApplication();

const reason = "this invitation was already used";
const spent = {
	failures: [{
		target: { kind: "room", id: "general-id" },
		reason,
		failure: { status: -12, reason, code: INVITATION_ENDED, detail: reason },
	}],
};
const general: RoomInfo = {
	id: "general-listing",
	name: "general",
	kind: "local",
	count: 2,
	origin: "",
	proof: "local",
	offers: "participant",
};

/** The element whose `id` is `id` in a rendered tree, if any. */
function find(node: ReactNode, id: string): { onClick?: () => void; disabled?: boolean } | null {
	if (Array.isArray(node)) {
		for (const child of node) {
			const found = find(child, id);
			if (found != null) return found;
		}
		return null;
	}
	if (!isValidElement<{ id?: string; children?: ReactNode; onClick?: () => void; disabled?: boolean }>(node)) {
		return null;
	}
	if (node.props.id === id) return node.props;
	return find(node.props.children, id);
}

/** A page restored from a workspace that holds one directory and one room
 * entered by an invitation, and the session that restored it. */
async function restored() {
	const current = snapshot();
	current.intent.directories.push({
		id: "directory",
		access: "directory-access",
		home: false,
		nick: "ada",
		nickAllocation: "exact",
		standing: null,
	});
	current.intent.conversations.push({
		kind: "room",
		id: "general-id",
		directory: "directory",
		name: "general",
		source: "source",
		access: null,
		accepted: "spent-entry",
		control: null,
		reconnect: "requested",
		standing: null,
		draft: "kept",
	});
	const read: string[] = [];
	// Each change the page tells the session takes the next generation.
	const changed: string[] = [];
	const session = viewer(
		linkedWorkspace("only", [], {
			snapshot: () => Promise.resolve(current),
			membershipChanged: (id: string) => {
				changed.push(id);
				return Promise.resolve(changed.length);
			},
			directoryReader: (id: string) =>
				Promise.resolve({
					namedRooms: (name: string) => {
						read.push(`${id}/${name}`);
						return Promise.resolve([general]);
					},
					free() {},
				}),
			prepareAcquisition: (_revision: string, _imports: string, _releases: string, intent: string) =>
				Promise.resolve({
					submit: () => {
						current.intent = JSON.parse(intent);
						return Promise.resolve({ status: "committed" });
					},
					free() {},
				}),
		}).workspace,
	);
	const page = new RoomsPage();
	const files = presentationFiles(page.projection, () => null);
	const projection = new ManagedProjection(page, session, files, () => {}, () => {});
	const stop = session.subscribe(() => projection.apply());
	await session.start();
	projection.apply();
	// The reader's link can act in the session, and the card renders what the
	// page holds now.
	page.projection.set({ managedAccess: { status: "active", effective: { permissions: ["interactWorkspace"] } } });
	page.projection.api.getInitialState = page.projection.api.getState;
	// The session reports the room's invitation spent.
	const status = membershipStatus(page.projection, () => {}, session.memberships);
	status(spent);
	// Each directory the card asks the session to connect again.
	const reached: string[] = [];
	const controller = fakeHandle<RoomsSessionController>({
		recoverRoom: managedRoomActions(page, session).recoverRoom,
		reachDirectory: (address: string) => {
			reached.push(address);
			return Promise.resolve("");
		},
	});
	/** The room card as the page shows it now. */
	const card = () => {
		const found = store.convByPersistId(page.projection, "general-id");
		assert(found?.type === "room");
		const conv = found;
		let rendered: ReactNode = null;
		function Card() {
			rendered = RoomRecovery({ conv, blocked: false });
			return rendered;
		}
		const markup = renderToStaticMarkup(
			h(
				RoomsProjectionProvider,
				{ value: page.projection },
				h(
					RoomsBrowserProvider,
					{ value: fakeHandle<RoomsBrowserController>({ toast() {} }) },
					h(RoomsSessionProvider, { value: controller }, h(CommitmentProvider, null, h(Card))),
				),
			),
		);
		return {
			conv,
			markup,
			press: find(rendered, "convcardRecoverRoom"),
			link: find(rendered, "convcardRecoveryLink"),
			retry: find(rendered, "convcardRecoveryDirectoryRetry"),
		};
	};
	/** The directory's discovery delivers its listing, as the session does. */
	const listing = (rooms: RoomInfo[]) =>
		projection.activity({
			cursor: "snapshot",
			event: {
				at: 0,
				target: { kind: "discovery", id: "directory" },
				notice: { kind: "discoverySnapshot", snapshot: { rooms, peers: [], omitted: 0 } },
			},
		}, false);
	const close = async () => {
		stop();
		page.projection.dispose();
		files.close();
		await session.close();
	};
	/** Whether the room waits on the change the reader asked for. */
	const busy = () => page.projection.get().membershipBusy.has("general-id");
	const heldDirs = () => page.projection.get().dirs;
	const setDirs = (dirs: Map<DirId, DirView>) => page.projection.set({ dirs });
	const home = () => page.projection.get().homeDirectory;
	return { current, read, changed, reached, card, listing, status, busy, close, heldDirs, setDirs, home };
}

Deno.test("a spent invitation waits for the directory's listing, then rejoins its listed room by name", async () => {
	const page = await restored();
	try {
		const waiting = page.card();
		assert(waiting.markup.includes(recoveryInvitationEndedUnheard), waiting.markup);
		assertEquals(waiting.press?.disabled, true, "nothing is pressed before the listing is read");
		page.listing([general]);
		const listed = page.card();
		assert(listed.markup.includes(recoveryRejoinByName), listed.markup);
		assertEquals(listed.link, null, "a listed room needs no link");
		assert(listed.press?.onClick != null, "the card shows its press");
		listed.press.onClick();
		for (let turn = 0; turn < 16; turn++) {
			const row = page.current.intent.conversations[0];
			if (row.kind === "room" && row.publicEntry != null) break;
			await new Promise((resolve) => setTimeout(resolve, 0));
		}
		assertEquals(page.read, ["directory/general"]);
		const [row] = page.current.intent.conversations;
		assert(row.kind === "room");
		const expected: RoomIntent = {
			kind: "room",
			id: "general-id",
			directory: "directory",
			name: "general",
			source: "source",
			access: null,
			publicEntry: { access: "directory-access" },
			publication: "general-listing",
			control: null,
			reconnect: "requested",
			standing: null,
			draft: "kept",
		};
		assertEquals(row, expected, "the row keeps its history and enters by name");
	} finally {
		await page.close();
	}
});

/** Press Rejoin by name on the restored room and wait for its commit. */
async function rejoin(page: Awaited<ReturnType<typeof restored>>) {
	page.listing([general]);
	const press = page.card().press;
	assert(press?.onClick != null, "the card shows its press");
	press.onClick();
	for (let turn = 0; turn < 16; turn++) {
		const row = page.current.intent.conversations[0];
		if (row.kind === "room" && row.publicEntry != null) break;
		await new Promise((resolve) => setTimeout(resolve, 0));
	}
	const [row] = page.current.intent.conversations;
	assert(row.kind === "room" && row.publicEntry != null, "the row enters by name");
	for (let turn = 0; turn < 16 && page.changed.length === 0; turn++) {
		await new Promise((resolve) => setTimeout(resolve, 0));
	}
	assertEquals(page.changed, ["general-id"], "the session is told the row changed");
	// A report that has not answered the change still holds the spent invitation.
	page.status(spent);
	await new Promise((resolve) => setTimeout(resolve, 0));
	assert(page.busy(), "the press waits on the session's answer to the change");
	press.onClick();
	await new Promise((resolve) => setTimeout(resolve, 0));
	assertEquals(page.read, ["directory/general"], "pressing again asks nothing more");
}

Deno.test("rejoining by name stays pressed until the session answers the change", async () => {
	const page = await restored();
	try {
		await rejoin(page);
		// A report that shows the changed row joining has not answered it.
		page.status({ failures: [] });
		await new Promise((resolve) => setTimeout(resolve, 0));
		assert(page.busy(), "a join under way holds the press");
		page.status({ failures: [], answered: { "general-id": 1 } });
		assertEquals(page.busy(), false, "the answered change ends the press");
	} finally {
		await page.close();
	}
});

Deno.test("rejoining by name ends on a new failure the session reports for the row", async () => {
	const page = await restored();
	try {
		await rejoin(page);
		const closed = "the room is closed";
		page.status({
			failures: [{
				target: { kind: "room", id: "general-id" },
				reason: closed,
				failure: { status: -12, reason: closed, detail: closed },
			}],
			answered: { "general-id": 1 },
		});
		assertEquals(page.busy(), false);
	} finally {
		await page.close();
	}
});

Deno.test("a spent invitation to a room its directory does not list asks for a new invitation", async () => {
	const page = await restored();
	try {
		page.listing([{ ...general, id: "other-listing", name: "other" }]);
		const unlisted = page.card();
		assert(unlisted.markup.includes(recoveryNewInvitationArrives), unlisted.markup);
		assert(!unlisted.markup.includes(recoveryRejoinByName), unlisted.markup);
		assert(unlisted.link != null, "the card takes a new link");
	} finally {
		await page.close();
	}
});

Deno.test("a spent invitation whose directory is disconnected offers to connect it, not a silent wait", async () => {
	const page = await restored();
	try {
		const { conv } = page.card();
		const dirs = new Map(page.heldDirs());
		const view = dirs.get(conv.dir);
		assert(view != null, "the room's directory is held");
		dirs.set(conv.dir, { ...view, session: "disconnected" });
		page.setDirs(dirs);
		const away = page.card();
		const name = directoryName(conv.dir, page.home());
		assert(away.markup.includes(recoveryInvitationEndedAway(name)), away.markup);
		assert(!away.markup.includes(recoveryInvitationEndedUnheard), away.markup);
		assert(away.markup.includes(directoryRetry), away.markup);
		assertEquals(away.press, null, "nothing waits on a listing that cannot arrive");
		assert(away.retry?.onClick != null, "the card offers the directory's retry");
		away.retry.onClick();
		await new Promise((resolve) => setTimeout(resolve, 0));
		assertEquals(page.reached, [view.address], "the press asks the session to connect the directory");
	} finally {
		await page.close();
	}
});
