// The page `notices_proof.ts` drives: the shipped notices, a refused join, the
// sidebar's rows, an operator page's head, and a surface that can close or
// leave before its answer arrives.
import { dirId } from "../../web/ui/rust/directory_id.ts";
import { useEffect, useState } from "react";
import { createRoot } from "react-dom/client";
import { MemoryRouter } from "react-router";
import { flushSync } from "react-dom";
import { ActionFeedback, useActionWait } from "../../web/ui/controls/ActionFeedback.tsx";
import { joinRefusalKeys, keepRefusedJoin, rememberJoinRefusal } from "../../web/ui/state/joining/refused_joins.ts";
import { rememberRefusal } from "../../web/ui/state/action_refusals.ts";
import { loadApplication } from "../../web/ui/rust/application.ts";
import { useAsyncAction } from "../../web/ui/behavior/async_action.ts";
import { AppActsProvider } from "../../web/ui/state/app_acts.ts";
import { SessionActsProvider } from "../../web/ui/session/acts.ts";
import { RoomsStoreProvider } from "../../web/ui/state/use_state.ts";
import { useLateRefusal, useSayLate } from "../../web/ui/behavior/late_refusal.ts";
import { SurfaceScope } from "../../web/ui/controls/Menu.tsx";
import { ModalProvider } from "../../web/ui/behavior/modal.ts";
import { JoinFeedback } from "../../web/ui/cards/JoinFeedback.tsx";
import { RefusedJoinRow } from "../../web/ui/sidebar/RefusedJoinRow.tsx";
import { InviteRow, RoomRow } from "../../web/ui/sidebar/rows.tsx";
import { StandingMenu } from "../../web/ui/rooms/Standing.tsx";
import { DmArchiveHistory, RoomArchiveHistory } from "../../web/ui/cards/ArchiveHistory.tsx";
import { RoomModeration } from "../../web/ui/cards/RoomModeration.tsx";
import { useRoomCapabilityActs } from "../../web/ui/cards/room_capability_acts.ts";
import { MessageGroup } from "../../web/ui/chat/Message.tsx";
import { OpsHead } from "../../web/ui/operations/Head.tsx";
import { CommitmentProvider } from "../../web/ui/behavior/commitment.tsx";
import { UnsavedForms } from "../../web/ui/state/view/unsaved_forms.ts";
import * as state from "../../web/ui/state/all.ts";
import { toast } from "../../web/ui/state/view/chrome.ts";
import { RoomsStore } from "../../web/ui/state/store.ts";
import { ErrorDetail } from "../../web/ui/controls/ErrorDetail.tsx";
import { createOperatorActivity } from "../../web/ui/session/operations/operator_activity.ts";
import { Toasts } from "../../web/ui/controls/Toast.tsx";
import type { BridgeForm } from "../../lib/bridge/form.ts";
import { OPEN_ROOM_POLICY } from "../../lib/room/policy.ts";
import { fakeHandle } from "../support/attached_link.ts";
import { RoomsError } from "../../lib/error_codes.ts";
import { type LateControl, LateControls } from "./late_controls.tsx";
import { type BridgedOver, type LeftSave, LeftSaves } from "./left_saves.tsx";
import { GrowingCard, type Growth } from "./card_growth.tsx";
import { type GrowingRecord, RecordCard, type ReturnedLog, ReturnedTo } from "./record_end.tsx";
import { AskedInThread, AskedInWriting, LeaveCard, OpenedTurn, OwnCard } from "./kept_forms.tsx";
import { DirectCard, LinksCard, Rejoin, RoomCard, SeatedCard } from "./notices_card.tsx";

/** What is on the page. Each part is put on fresh, or taken off. */
interface View {
	/** A surface that can stay mounted but closed. */
	surface: "shown" | "closed" | "gone";
	/** The sidebar's rows, and whether the sidebar they are in is hidden. */
	rows: boolean;
	hidden: boolean;
	/** A room card's own acts. */
	acts: boolean;
	/** A message that was not sent, holding what it was to send. */
	unsent: "failed" | "unconfirmed" | null;
	/** A room card, open on its capabilities. */
	card: boolean;
	/** A moderator's list, and whether the member it offers to remove is there. */
	moderation: "listed" | "gone" | null;
	/** A room card, open on the reader's own bridge identity. */
	seated: boolean;
	/** An operations links tab. */
	links: boolean;
	/** The composer's way back into a room. */
	rejoin: "shown" | "hidden" | "moved" | "gone";
	/** A direct message's card that can move to another. */
	directs: boolean;
	/** The join card's own account of the join the sidebar kept. */
	joinCard: boolean;
	/** The reader's own member card. */
	ownCard: boolean;
	/** A room's card, open and asking whether to leave. */
	leaveCard: boolean;
	/** An agent's question answered in writing, while its connection holds or not. */
	question: "in its thread" | "in its view" | "in a view within it" | "reached" | "cut off" | "settled" | null;
	/** An opened record's card, closed or open, before and after its record. */
	growth: Growth | null;
	record: GrowingRecord | null;
	/** A log whose reader comes back to where they left it. */
	returned: ReturnedLog | null;
	/** One control whose card or row goes before its answer. */
	late: LateControl | null;
	/** One form to leave while its save runs. */
	left: LeftSave | BridgedOver | null;
}

export interface NoticesPage {
	show(patch: Partial<View>): void;
	/** Answer through `useSayLate`. */
	answer(why: string): void;
	/** Settle the act the surface's button started. */
	settle(why: string): void;
	/** Settle the leave and the invitation the rows asked for. */
	refuseRows(why: string): void;
	/** Refuse every act the card asked for. */
	refuseActs(why: string): void;
	/** Let every act the card asked for go through. */
	landActs(): void;
	/** Let only the last of them go through. */
	landLastAct(): void;
	/** Put another room under the card, as the browser's Back does. */
	showOtherRoom(): void;
	/** Ask for the join kept again and refuse it as before. */
	refuseRetry(): void;
	/** Say why the operator page's last read was refused. */
	refuseOps(why: string): void;
	/** Raise a notice as any part of the page does. */
	raise(text: string): void;
	/** Refuse an act whose reason has been on the page all along with a wait. */
	wait(seconds: number): void;
	keepJoin(): void;
	/** The directory asks the join kept to wait. */
	waitJoin(): void;
	/** Settle the retry under way to whether its room opened. */
	retried(opened: boolean): void;
	/** How many times the card left its room. */
	left: number;
	/** The tab Settings is open on, or null while it is closed. */
	settingsTab(): string | null;
	/** What the message's own controls asked for. */
	pressed: string[];
	/** How many times the page left Operations for a conversation. */
	shows: number;
	/** Open a direct line to someone on a directory, or stop doing so. */
	openDirect(peer: string | null, on?: string): void;
	/** How many times an opening was stopped from the sidebar. */
	stopped: number;
}

const store = new RoomsStore();
store.set({ access: { status: "active", effective: { permissions: ["interactWorkspace"] } } });
let formReads = 0;
const identity: BridgeForm = {
	scope: "libera",
	title: "Your identity",
	said: "Rooms only.",
	fields: [
		{ kind: "text", id: "nick", label: "Nick", required: true },
		{ kind: "secret", id: "password", label: "Password", required: false },
	],
	actions: [
		{
			id: "link",
			label: "Link",
			busyLabel: "Linking",
			tone: "primary",
			remembered: true,
			stop: { id: "cancel", label: "Cancel link" },
		},
		{ id: "cancel", label: "Cancel link", busyLabel: "Cancelling", tone: "quiet", remembered: false },
	],
};
let show: NoticesPage["show"] = () => {};
let answer: NoticesPage["answer"] = () => {};
let asked: PromiseWithResolvers<void>[] = [];
const ask = () => {
	const next = Promise.withResolvers<void>();
	asked.push(next);
	return next.promise;
};
/** As the controller settles a verb: its refusal is the string it answers with. */
const answered = (work: Promise<void>) => work.then(() => "", (error: Error) => error.message);
let leave = Promise.withResolvers<void>();
let invitation = Promise.withResolvers<string>();
let act = Promise.withResolvers<void>();
let retry = Promise.withResolvers<boolean>();
const acts = fakeHandle<Parameters<typeof SessionActsProvider>[0]["value"]>({
	refreshOpsCap: () => Promise.resolve(),
	setKeepHistory: ask,
	setRoomProfile: ask,
	selectOwnedArchive: ask,
	clearRoomsState: () => answered(ask()),
	importRoomsState: () => answered(ask()),
	leaveDirectory: ask,
	// A bridge says where the seat stands, so each read declares a new form.
	bridgeForm: () => Promise.resolve({ ...structuredClone(identity), said: `Read ${++formReads} times.` }),
	submitBridgeForm: () => answered(ask()),
	operatorActivity: createOperatorActivity(),
	runOperatorInventoryAction: (_selection, request) => request(),
	publishPeeredRoom: () => answered(ask()),
	recoverRoom: () => answered(ask()),
	recoverDm: () => answered(ask()),
	dirAddress: () => "directory",
	createRoomLink: () => answered(ask()),
	setManagedRoomPolicy: () => answered(ask()),
	watchRoom: () => answered(ask()),
	askRoomMemberOut: () => answered(ask()),
	shareArchiveHistory: () => answered(ask()),
	readOpsBundle: () => Promise.resolve(""),
	watchOpsBundle: () => () => {},
	replaceOpsBundle: () => ask().then(() => ({ bundle: "", failures: [] })),
	leaveConversation: (key) => {
		if (key === room.key) return answered((leave = Promise.withResolvers<void>()).promise);
		if (key === direct.key) return answered(ask());
		page.left++;
		return Promise.resolve("");
	},
	retryJoin: () => (retry = Promise.withResolvers<boolean>()).promise,
});
const app = fakeHandle<Parameters<typeof AppActsProvider>[0]["value"]>({
	toast: (kind, text) => toast(store, kind, text),
	showError: (detail) => state.openLayer(store, { kind: "error", ...detail }),
	closeLayer: (kind) => state.closeLayer(store, kind),
	aboutMember: (about) => state.openLayer(store, { kind: "member", about }),
	showDirectory: () => state.closeLayers(store),
	setSettingsTab: (tab) => state.setSettingsTab(store, tab),
	openSettings: () => state.openLayer(store, { kind: "settings" }),
	cancelConversationOpening: () => {
		page.stopped++;
		page.openDirect(null);
	},
	showActiveConversation: async (selection) => {
		if (await selection !== false) page.shows++;
	},
});

function Surface({ shown }: { shown: boolean }) {
	const sayLate = useSayLate(shown);
	answer = (why) => sayLate(why, (said) => `Late answer: ${said}`);
	const run = useAsyncAction(
		() => (act = Promise.withResolvers<void>()).promise,
		useLateRefusal((why) => `Late act: ${why}`),
		shown,
	);
	return <button type="button" id="act" onClick={() => void run.run()}>Act</button>;
}

const directory = dirId("directory");
state.openDir(store, directory, "directory");
state.patchDir(store, directory, {
	session: "connected",
	dmablePeers: new Map([["cy", { name: "cy", registrationId: "registration" }]]),
});
const room = state.ensureRoom(store, directory, "lobby", { persistId: "lobby", policy: OPEN_ROOM_POLICY });
const direct = state.restoreDm(store, directory, "cy", "registration", "cy", false)!;
const other = state.restoreDm(store, directory, "bo", "other", "bo", false)!;
const where = { name: null, mark: undefined };
const invite = { id: "den", dir: directory, label: "den", from: "bo" } as const;

function Rows() {
	const answer = () => (invitation = Promise.withResolvers<string>()).promise;
	return (
		<ul>
			<RoomRow
				conv={room}
				bridgedFrom={null}
				unread={0}
				here={false}
				where={where}
				home={null}
				phase="connected"
				onPick={() => {}}
				onAbout={() => {}}
			/>
			<InviteRow invite={invite} where={where} onTake={answer} onDrop={answer} />
		</ul>
	);
}

/** What a room's card offers: its access, its history, and the reader's standing. */
function Acts() {
	const access = useRoomCapabilityActs(room, "local");
	return (
		<>
			<button type="button" id="access" onClick={access.createLink}>Access</button>
			<StandingMenu own={null} effective="" follows="you" about="#lobby" onSay={ask} disabled={false} />
			<RoomArchiveHistory conv={room} you="ada" />
			<div id="direct">
				<DmArchiveHistory conv={direct} />
			</div>
		</>
	);
}

/** A refused line the reader typed past, as the log draws it. */
function Unsent({ sending }: { sending: "failed" | "unconfirmed" }) {
	const draft = { text: "first", files: [], previews: [] };
	const submitted = { kind: "send", original: "first", text: "first", files: [], previewUrls: [] } as const;
	const item = { ...state.chatItem(store, "ada", "first", true, sending), unsent: { draft, submitted } };
	return (
		<div id="unsent">
			<MessageGroup
				group={{ from: "ada", mine: true, showTime: false, items: [item] }}
				nick="ada"
				convKey={room.key}
				onRetry={() => page.pressed.push("retry")}
				onWithdraw={() => page.pressed.push("discard")}
				changing={undefined}
				bridge={undefined}
			/>
		</div>
	);
}

/** The members a moderator can remove. Bo stays, and Cy can go offline. */
function Moderation({ listed }: { listed: boolean }) {
	const moderated = { ...room, grants: new Set(["steward"] as const) };
	useEffect(() => {
		const standing = (online: boolean) => ({ online, away: "" });
		const here = new Map([["bo", standing(true)], ["cy", standing(listed)]]);
		store.set({ members: new Map(store.get().members).set(room.key, here) });
	}, [listed]);
	return (
		<div id="moderation">
			<RoomModeration conv={moderated} you="ada" available administeredBridge={null} />
		</div>
	);
}

function ProbeWait() {
	return <ActionFeedback {...useActionWait("probe")} />;
}

function CardWait() {
	const target = { directory: "directory", room: "plans" };
	const wait = useActionWait(joinRefusalKeys(target.directory, target.room));
	return <JoinFeedback {...wait} target={target} answered={false} />;
}

function Page() {
	const [view, setView] = useState<View>({
		surface: "shown",
		rows: false,
		hidden: false,
		acts: false,
		unsent: null,
		card: false,
		seated: false,
		moderation: null,
		links: false,
		rejoin: "gone",
		directs: false,
		joinCard: false,
		ownCard: false,
		leaveCard: false,
		question: null,
		late: null,
		left: null,
		growth: null,
		record: null,
		returned: null,
	});
	const [forms] = useState(() => new UnsavedForms());
	show = (patch) => flushSync(() => setView((held) => ({ ...held, ...patch })));
	return (
		<>
			{view.surface !== "gone" && <Surface shown={view.surface === "shown"} />}
			{view.rows && (
				<SurfaceScope hidden={view.hidden} returnTo="act">
					<Rows />
				</SurfaceScope>
			)}
			{view.acts && (
				<CommitmentProvider unsavedForms={forms}>
					<Acts />
				</CommitmentProvider>
			)}
			{view.rejoin !== "gone" && (
				<Rejoin
					store={store}
					directory={directory}
					direct={direct}
					at={view.rejoin}
				/>
			)}
			{view.links && <LinksCard />}
			{view.directs && <DirectCard store={store} directory={directory} peers={[direct, other]} />}
			{view.joinCard && (
				<div id="joinCard">
					<CardWait />
				</div>
			)}
			{view.ownCard && <OwnCard store={store} directory={directory} />}
			{view.leaveCard && <LeaveCard store={store} directory={directory} />}
			{(view.question === "in its view" || view.question === "in a view within it") && (
				<OpenedTurn key={view.question} ask={ask} nested={view.question === "in a view within it"} />
			)}
			{view.question === "in its thread" && (
				<SurfaceScope hidden={view.hidden} returnTo="act">
					<AskedInThread store={store} directory={directory} ask={ask} />
				</SurfaceScope>
			)}
			{(view.question === "reached" || view.question === "cut off" || view.question === "settled") && (
				<AskedInWriting at={view.question} sent={page.pressed} ask={ask} />
			)}
			{view.late != null && <LateControls shown={view.late} store={store} direct={direct} ask={ask} />}
			{view.growth != null && <GrowingCard {...view.growth} />}
			{view.record != null && <RecordCard {...view.record} />}
			{view.returned != null && <ReturnedTo {...view.returned} />}
			{view.left != null && <LeftSaves shown={view.left} room={room} ask={ask} />}
			<div id="wait">
				<ProbeWait />
			</div>
			{view.moderation != null && <Moderation listed={view.moderation === "listed"} />}
			{view.card && <RoomCard store={store} directory={directory} />}
			{view.seated && <SeatedCard store={store} directory={directory} />}
			{view.unsent != null && <Unsent sending={view.unsent} />}
			<MemoryRouter>
				<OpsHead cap="listeners">Listeners</OpsHead>
			</MemoryRouter>
			<ul>
				<RefusedJoinRow onCard={null} />
			</ul>
			<ErrorDetail />
			<Toasts />
		</>
	);
}

const page: NoticesPage = {
	show: (patch) => show(patch),
	answer: (why) => answer(why),
	settle: (why) => act.reject(new Error(why)),
	refuseRows: (why) => {
		leave.reject(new Error(why));
		invitation.resolve(why);
	},
	refuseActs: (why) => {
		for (const act of asked) act.reject(new Error(why));
		asked = [];
	},
	showOtherRoom: () => {
		const { key } = state.ensureRoom(store, directory, "cellar", {
			persistId: "cellar",
			policy: OPEN_ROOM_POLICY,
		});
		state.showConv(store, key);
	},
	landActs: () => {
		for (const act of asked) act.resolve();
		asked = [];
	},
	landLastAct: () => asked.pop()?.resolve(),
	refuseRetry: () => {
		page.keepJoin();
		retry.resolve(false);
	},
	refuseOps: (why) => state.setOpsRefused(store, "listeners", why),
	raise: (text) => toast(store, "failure", text),
	wait: (seconds) =>
		void rememberRefusal(
			store,
			"probe",
			new RoomsError("rate-limited", `retry-after-ms=${seconds * 1000}; scope=message; owner=session`),
		),
	keepJoin: () =>
		keepRefusedJoin(store, { directory: "directory", room: "plans", asked: null, text: "The route broke." }),
	waitJoin: () =>
		void rememberJoinRefusal(
			store,
			"directory",
			"plans",
			new RoomsError("rate-limited", "retry-after-ms=5000; scope=join; owner=session"),
		),
	retried: (opened) => retry.resolve(opened),
	left: 0,
	settingsTab: () => {
		const { layers, settingsTab } = store.get();
		return state.layerOf(layers, "settings") == null ? null : settingsTab;
	},
	pressed: [],
	shows: 0,
	openDirect: (peer, on = directory) =>
		store.set({
			opening: new Map(peer == null ? [] : [[null, { target: { kind: "direct", directory: on, peer } }]]),
		}),
	stopped: 0,
};
// The operations links read what they are given through the Rust application.
await loadApplication(fetch("/rooms.wasm"));
Object.assign(globalThis, { notices: page });

createRoot(document.getElementById("app")!).render(
	<RoomsStoreProvider value={store}>
		<AppActsProvider value={app}>
			<SessionActsProvider value={acts}>
				<ModalProvider>
					<Page />
				</ModalProvider>
			</SessionActsProvider>
		</AppActsProvider>
	</RoomsStoreProvider>,
);
