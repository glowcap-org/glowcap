// The phone page `notices_proof.ts` drives: the shipped sidebar over the join
// card it asks through, as the page draws them while the list is up.
import { useMemo } from "react";
import { MemoryRouter } from "react-router";
import { createRoot } from "react-dom/client";
import { fixture } from "../support/managed_controller.ts";
import { fakeHandle } from "../support/managed_link.ts";
import { RoomsError } from "../../lib/error_codes.ts";
import { rememberJoinRefusal } from "../../web/ui/admission_feedback.ts";
import { CommitmentProvider } from "../../web/ui/commitment.tsx";
import { ManagedSessionProvider } from "../../web/ui/session/managed/context.tsx";
import { Sidebar } from "../../web/ui/shell/Sidebar.tsx";
import { JoinCard } from "../../web/ui/cards/JoinCard.tsx";
import { SurfaceScope } from "../../web/ui/Menu.tsx";
import { ModalProvider } from "../../web/ui/modal.ts";
import { Toasts } from "../../web/ui/Toast.tsx";
import { type RoomsBrowserController, RoomsBrowserProvider } from "../../web/ui/controller/browser.ts";
import { RoomsSessionProvider } from "../../web/ui/controller/session.ts";
import { RoomsProjectionProvider, useRoomsState } from "../../web/ui/hooks.ts";
import { directoryDestinationContext, resolveJoin } from "../../web/ui/joining.ts";
import * as store from "../../web/ui/store.ts";

export interface PhonePage {
	/** What the page was asked to do to the room it holds, in order. */
	asked: string[];
	/** How many times the page asked for the room. */
	joins: number;
	/** How many times the card closed its fields to join. */
	sent: number;
	/** Have the directory list a room of this name. */
	list(name: string): void;
	/** Refuse another room's reconnect with a wait, then open the one asked for. */
	land(): void;
	/** Put a phone's list over the card, then refuse the join under way. */
	refuseLink(): void;
}

const f = fixture();
const { projection } = f.page;
const session = f.session;
const kind = new URLSearchParams(location.search).get("kind");
/** On a desktop, where the room asked for opens and takes the card away. */
const lands = kind === "lands";
/** Where the server named is too busy to answer. */
const busy = kind === "busy";
/** On a desktop, where the card itself meets a wait. */
const carded = kind === "card";
/** On a desktop, where the sidebar's field stays live while the card joins. */
const moving = kind === "moving";
/** Where the card itself joins by a pasted link. */
const linked = kind === "link";
const link = Promise.withResolvers<never>();
const limited = () => new RoomsError("rate-limited", "retry-after-ms=60000; scope=join; owner=directory");
const opening = Promise.withResolvers<string>();
const answer = () => {
	phone.joins++;
	return lands
		? opening.promise
		: moving
		? link.promise
		: Promise.reject(kind === "wait" || carded ? limited() : new Error("the route broke"));
};
session.actions.publicRoom = answer;
session.actions.createRoom = answer;
session.actions.roomLink = () => {
	phone.joins++;
	return link.promise;
};
if (busy) session.actions.directory = () => Promise.reject(new RoomsError("admission-busy", ""));
if (lands) {
	session.navigation.selectAfterCommit = () => {
		const conv = store.ensureRoom(projection, f.id, "plans", { persistId: "plans" });
		store.setRoomMembership(projection, conv.key, { state: "joined" });
		store.switchTo(projection, conv.key);
		return Promise.resolve();
	};
}
store.openDir(projection, f.id, f.route);
if (lands) store.patchDir(projection, f.id, { session: "connected" });
const held = store.ensureRoom(projection, f.id, "lobby", { persistId: "lobby" });
store.setRoomMembership(projection, held.key, { state: "joined" });
store.deliver(projection, held.key, {
	...store.chatItem(projection, "ada", "not sent", true, "failed"),
	unsent: {
		draft: { text: "not sent", files: [], previews: [] },
		submitted: { kind: "send", original: "not sent", text: "not sent", files: [], previewUrls: [] },
	},
});
const mobile = !lands && !busy && !carded && !moving;
projection.set({ mobile, listScreen: mobile && !linked, homeDirectory: f.id, activeKey: null });
// A room joined before, which a link pasted since does not name.
if (linked) projection.set({ remembered: { ...projection.get().remembered, room: "lobby-before" } });
const phone: PhonePage = {
	asked: [],
	joins: 0,
	sent: 0,
	list: (name) =>
		store.setLiveRoom(projection, f.id, {
			id: name,
			name,
			kind: "local",
			count: 1,
			origin: "",
			proof: "local",
			offers: "participant",
		}),
	land: () => {
		rememberJoinRefusal(projection, f.id, "annex", limited());
		opening.resolve("room");
	},
	refuseLink: () => {
		projection.set({ listScreen: true });
		link.reject(new Error("the route broke"));
	},
};
new MutationObserver((changes) => {
	// A join that is over by now still left the mark it took off.
	for (const { target, oldValue } of changes) {
		if (oldValue === null && target instanceof HTMLElement && target.matches(".join-fields")) phone.sent++;
	}
}).observe(document, { subtree: true, attributeFilter: ["inert"], attributeOldValue: true });
const browser = fakeHandle<RoomsBrowserController>({
	editJoin: (edit) => store.editJoin(projection, edit),
	showRail: (shown) => store.showRail(projection, shown),
	showJoinCard: () => store.showJoinCard(projection),
	toast: (kind, text) => store.toast(projection, kind, text),
	showActiveConversation: async (shown) => {
		await shown;
	},
	aboutConversation: (pane, asking) => void phone.asked.push(`${pane} ${asking}`),
});
const controller = {
	...f.controller,
	showConv: (key: string) => {
		store.switchTo(projection, key);
		return Promise.resolve(true);
	},
	leaveRoom: () => {
		phone.asked.push("left");
		return Promise.resolve();
	},
} as typeof f.controller;

function Page() {
	const state = useRoomsState((held) => held);
	const at = (address: string) => controller.directoryId(address);
	const context = useMemo(
		() => directoryDestinationContext({ id: f.id, address: controller.dirAddress(f.id) }, null, at),
		[],
	);
	const answers = store.answers(projection);
	const resolved = resolveJoin(answers, state.dirs, context, at);
	const listed = store.railShown(state);
	return (
		<>
			<div id="rail">
				<Sidebar
					canInteract
					cardUp
					dirs={state.dirs}
					homeDirectory={state.homeDirectory}
					directoryContext={context}
					activeKey={state.activeKey}
					acting={f.id}
					join={answers}
					joinResolution={resolved}
					railShown={listed}
					mobile={state.mobile}
					standing=""
					invites={state.invites}
					settingsOpen={false}
				/>
			</div>
			<SurfaceScope hidden={state.mobile && listed} returnTo="roomsRailToggle">
				<div id="work" style={state.mobile && listed ? { visibility: "hidden" } : undefined}>
					{!(lands && state.activeKey !== null) && (
						<JoinCard
							canInteract
							answers={answers}
							resolved={resolved}
							dirs={state.dirs}
							directoryContext={context}
						/>
					)}
				</div>
			</SurfaceScope>
			<Toasts toasts={state.toasts} />
		</>
	);
}
Object.assign(globalThis, { phone });

createRoot(document.getElementById("app")!).render(
	<RoomsProjectionProvider value={projection}>
		<RoomsBrowserProvider value={browser}>
			<RoomsSessionProvider value={controller}>
				<ModalProvider>
					<ManagedSessionProvider value={session}>
						<MemoryRouter>
							<CommitmentProvider unsavedForms={f.page.unsavedForms}>
								<Page />
							</CommitmentProvider>
						</MemoryRouter>
					</ManagedSessionProvider>
				</ModalProvider>
			</RoomsSessionProvider>
		</RoomsBrowserProvider>
	</RoomsProjectionProvider>,
);
