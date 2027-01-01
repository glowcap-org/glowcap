// The phone page `notices_proof.ts` drives: the shipped sidebar over the join
// card it asks through, as the page draws them while the list is up.
import { MemoryRouter } from "react-router";
import { createRoot } from "react-dom/client";
import { fixture } from "../support/session_acts.ts";
import { fakeHandle } from "../support/attached_link.ts";
import { RoomsError } from "../../lib/error_codes.ts";
import { rememberJoinRefusal } from "../../web/ui/state/joining/refused_joins.ts";
import { CommitmentProvider } from "../../web/ui/behavior/commitment.tsx";
import { SessionProvider } from "../../web/ui/session/context.tsx";
import { Sidebar } from "../../web/ui/sidebar/Sidebar.tsx";
import { JoinCard } from "../../web/ui/cards/JoinCard.tsx";
import { SurfaceScope } from "../../web/ui/controls/Menu.tsx";
import { ModalProvider } from "../../web/ui/behavior/modal.ts";
import { Toasts } from "../../web/ui/controls/Toast.tsx";
import { type AppActs, AppActsProvider } from "../../web/ui/state/app_acts.ts";
import { SessionActsProvider } from "../../web/ui/session/acts.ts";
import { RoomsStoreProvider, useRoomsState } from "../../web/ui/state/use_state.ts";
import { JoinFormProvider } from "../../web/ui/rooms/join_form.tsx";
import * as state from "../../web/ui/state/all.ts";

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
f.tab.store.set({ access: { status: "active", effective: { permissions: ["interactWorkspace"] } } });
const { store } = f.tab;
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
session.requests.publicRoom = answer;
session.requests.createRoom = answer;
session.requests.roomLink = () => {
	phone.joins++;
	return link.promise;
};
if (busy) session.requests.directory = () => Promise.reject(new RoomsError("admission-busy", ""));
if (lands) {
	session.navigation.selectAfterCommit = () => {
		const conv = state.ensureRoom(store, f.id, "plans", { persistId: "plans" });
		state.setRoomMembership(store, conv.key, { state: "joined" });
		state.switchTo(store, conv.key);
		return Promise.resolve();
	};
}
state.openDir(store, f.id, f.route);
state.patchDir(store, f.id, { nick: "ada", session: "connected" });
const held = state.ensureRoom(store, f.id, "lobby", { persistId: "lobby" });
state.setRoomMembership(store, held.key, { state: "joined" });
state.deliver(store, held.key, {
	...state.chatItem(store, "ada", "not sent", true, "failed"),
	unsent: {
		draft: { text: "not sent", files: [], previews: [] },
		submitted: { kind: "send", original: "not sent", text: "not sent", files: [], previewUrls: [] },
	},
});
const mobile = !lands && !busy && !carded && !moving;
store.set({ mobile, listScreen: mobile && !linked, homeDirectory: f.id, activeKey: null });
// A room joined before, which a link pasted since does not name.
if (linked) store.set({ remembered: { ...store.get().remembered, room: "lobby-before" } });
const phone: PhonePage = {
	asked: [],
	joins: 0,
	sent: 0,
	list: (name) =>
		state.setLiveRoom(store, f.id, {
			id: name,
			name,
			kind: "local",
			count: 1,
			origin: "",
			proof: "local",
			offers: "participant",
		}),
	land: () => {
		rememberJoinRefusal(store, f.id, "annex", limited());
		opening.resolve("room");
	},
	refuseLink: () => {
		store.set({ listScreen: true });
		link.reject(new Error("the route broke"));
	},
};
new MutationObserver((changes) => {
	// A join that is over by now still left the mark it took off.
	for (const { target, oldValue } of changes) {
		if (oldValue === null && target instanceof HTMLElement && target.matches(".join-fields")) phone.sent++;
	}
}).observe(document, { subtree: true, attributeFilter: ["inert"], attributeOldValue: true });
const app = fakeHandle<AppActs>({
	openSession: f.tab.openSession,
	editJoin: (edit) => state.editJoin(store, edit),
	showRail: (shown) => state.showRail(store, shown),
	showJoinCard: () => state.showJoinCard(store),
	toast: (kind, text) => state.toast(store, kind, text),
	showActiveConversation: async (shown) => {
		await shown;
	},
	aboutConversation: (pane, asking) => void phone.asked.push(`${pane} ${asking}`),
});
const acts = {
	...f.acts,
	showConv: (key: string) => {
		state.switchTo(store, key);
		return Promise.resolve(true);
	},
	leaveConversation: () => {
		phone.asked.push("left");
		return Promise.resolve("");
	},
} as typeof f.acts;

function Page() {
	const now = useRoomsState((held) => held);
	const listed = state.railShown(now);
	return (
		<JoinFormProvider shown={!(lands && now.activeKey !== null)}>
			<div id="rail">
				<Sidebar
					activeKey={now.activeKey}
					railShown={listed}
				/>
			</div>
			<SurfaceScope hidden={now.mobile && listed} returnTo="roomsRailToggle">
				<div id="work" style={now.mobile && listed ? { visibility: "hidden" } : undefined}>
					{!(lands && now.activeKey !== null) && <JoinCard />}
				</div>
			</SurfaceScope>
			<Toasts />
		</JoinFormProvider>
	);
}
Object.assign(globalThis, { phone });

createRoot(document.getElementById("app")!).render(
	<RoomsStoreProvider value={store}>
		<AppActsProvider value={app}>
			<SessionActsProvider value={acts}>
				<ModalProvider>
					<SessionProvider value={session}>
						<MemoryRouter>
							<CommitmentProvider unsavedForms={f.tab.unsavedForms}>
								<Page />
							</CommitmentProvider>
						</MemoryRouter>
					</SessionProvider>
				</ModalProvider>
			</SessionActsProvider>
		</AppActsProvider>
	</RoomsStoreProvider>,
);
