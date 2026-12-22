// The page `notices_proof.ts` drives: the shipped notices, a refused join, the
// sidebar's rows, an operator page's head, and a surface that can close or
// leave before its answer arrives.
import { useState } from "react";
import { createRoot } from "react-dom/client";
import { flushSync } from "react-dom";
import { keepRefusedJoin } from "../../web/ui/admission_feedback.ts";
import { loadApplication } from "../../web/ui/application.ts";
import { useAsyncAction } from "../../web/ui/async_action.ts";
import { RoomsBrowserProvider } from "../../web/ui/controller/browser.ts";
import { RoomsSessionProvider } from "../../web/ui/controller/session.ts";
import { RoomsProjectionProvider, useRoomsState } from "../../web/ui/hooks.ts";
import { useLateRefusal, useSayLate } from "../../web/ui/late_refusal.ts";
import { SurfaceScope } from "../../web/ui/Menu.tsx";
import { ModalProvider } from "../../web/ui/modal.ts";
import { JoinRefusal } from "../../web/ui/sidebar/JoinRefusal.tsx";
import { InviteRow, RoomRow } from "../../web/ui/sidebar/rows.tsx";
import { StandingMenu } from "../../web/ui/Standing.tsx";
import { DmArchiveHistory, RoomArchiveHistory } from "../../web/ui/cards/ArchiveHistory.tsx";
import { useRoomCapabilityActs } from "../../web/ui/room_capability_acts.ts";
import { sendControlsFor } from "../../web/ui/send_controls.ts";
import { MessageGroup } from "../../web/ui/panes/Message.tsx";
import { OpsHead } from "../../web/ui/ops/Head.tsx";
import { dirId } from "../../web/ui/directory.ts";
import * as store from "../../web/ui/store.ts";
import { toast } from "../../web/ui/store/chrome.ts";
import { PageProjection } from "../../web/ui/store/projection.ts";
import { Toasts } from "../../web/ui/Toast.tsx";
import { OPEN_ROOM_POLICY } from "../../lib/room/policy.ts";
import { fakeHandle } from "../support/managed_link.ts";
import { LinksCard, Rejoin, RoomCard } from "./notices_card.tsx";

export interface NoticesPage {
	/** Put a surface on the page, keep it mounted but closed, or take it off. */
	surface(state: "shown" | "closed" | "gone"): void;
	/** Answer through `useSayLate`. */
	answer(why: string): void;
	/** Settle the act the surface's button started. */
	settle(why: string): void;
	/** Put the sidebar's rows on the page, or take them off. */
	rows(shown: boolean): void;
	/** Hide the sidebar the rows are in, or show it, without taking it off. */
	hideRows(hidden: boolean): void;
	/** Settle the leave and the invitation the rows asked for. */
	refuseRows(why: string): void;
	/** Put the card's own acts on the page, or take them off. */
	acts(shown: boolean): void;
	/** Refuse every act the card asked for. */
	refuseActs(why: string): void;
	/** Say why the operator page's last read was refused. */
	refuseOps(why: string): void;
	/** Raise a notice as any part of the page does. */
	raise(text: string): void;
	keepJoin(): void;
	/** Settle the retry under way to whether its room opened. */
	retried(opened: boolean): void;
	/** Put a message that was not sent on the page, holding what it was to send. */
	unsent(state: "failed" | "unconfirmed"): void;
	/** Put a fresh room card on the page, open on its capabilities, or take it off. */
	card(shown: boolean): void;
	/** Put a fresh operations links tab on the page, or take it off. */
	links(shown: boolean): void;
	/** Put the way back into a room on the page, hide it, or take it off. */
	rejoin(state: "shown" | "hidden" | "gone"): void;
	/** How many times the card left its room. */
	left: number;
	/** What the message's own controls asked for. */
	pressed: string[];
	/** How many times the page left Operations for a conversation. */
	shows: number;
}

const projection = new PageProjection();
let surface: NoticesPage["surface"] = () => {};
let answer: NoticesPage["answer"] = () => {};
let rows: NoticesPage["rows"] = () => {};
let hideRows: NoticesPage["hideRows"] = () => {};
let unsent: NoticesPage["unsent"] = () => {};
let card: NoticesPage["card"] = () => {};
let rejoin: NoticesPage["rejoin"] = () => {};
let links: NoticesPage["links"] = () => {};
let acts: NoticesPage["acts"] = () => {};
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
const session = fakeHandle<Parameters<typeof RoomsSessionProvider>[0]["value"]>({
	refreshOpsCap: () => Promise.resolve(),
	recoverRoom: () => answered(ask()),
	dirAddress: () => "directory",
	createRoomLink: () => answered(ask()),
	shareArchiveHistory: () => answered(ask()),
	readOpsBundle: () => Promise.resolve(""),
	watchOpsBundle: () => () => {},
	replaceOpsBundle: () => ask().then(() => ({ bundle: "", failures: [] })),
	endConv: () => {
		page.left++;
		return Promise.resolve("");
	},
	retryJoin: () => (retry = Promise.withResolvers<boolean>()).promise,
});
const browser = fakeHandle<Parameters<typeof RoomsBrowserProvider>[0]["value"]>({
	toast: (kind, text) => toast(projection, kind, text),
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
store.openDir(projection, directory, "directory");
const room = store.ensureRoom(projection, directory, "lobby", { persistId: "lobby", policy: OPEN_ROOM_POLICY });
const direct = store.restoreDm(projection, directory, "cy", "registration", "cy", false)!;
const where = { name: null, mark: undefined };
const invite = { id: "den", dir: directory, way: "handed", label: "den", from: "bo", link: "" } as const;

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
				canInteract
				onPick={() => {}}
				onLeave={() => (leave = Promise.withResolvers<void>()).promise}
				onAbout={() => {}}
			/>
			<InviteRow invite={invite} where={where} canInteract onTake={answer} onDrop={answer} />
		</ul>
	);
}

/** What a room's card offers: its access, its history, and the reader's standing. */
function Acts() {
	const access = useRoomCapabilityActs(room, "local");
	return (
		<>
			<button type="button" id="access" onClick={access.createLink}>Access</button>
			<StandingMenu own={null} effective="" follows="you" about="#lobby" onSay={ask} />
			<RoomArchiveHistory conv={room} you="ada" />
			<div id="direct">
				<DmArchiveHistory conv={direct} shares={[]} />
			</div>
		</>
	);
}

/** A refused line the reader typed past, as the log draws it. */
function Unsent({ state }: { state: "failed" | "unconfirmed" }) {
	const draft = { text: "first", files: [], previews: [] };
	const submitted = { kind: "send", original: "first", text: "first", files: [], previewUrls: [] } as const;
	const line = { ...store.chatItem(projection, "ada", "first", true, state), retryable: false };
	const item = { ...line, unsent: { draft, submitted } };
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
				sendControls={sendControlsFor("attached")}
			/>
		</div>
	);
}

function Page() {
	const [carded, setCarded] = useState(false);
	card = (shown) => flushSync(() => setCarded(shown));
	const [rejoining, setRejoining] = useState<Parameters<NoticesPage["rejoin"]>[0]>("gone");
	rejoin = (state) => flushSync(() => setRejoining(state));
	const [linked, setLinked] = useState(false);
	links = (shown) => flushSync(() => setLinked(shown));
	const [acting, setActing] = useState(false);
	acts = (shown) => flushSync(() => setActing(shown));
	const [sent, setSent] = useState<Parameters<NoticesPage["unsent"]>[0] | null>(null);
	unsent = (state) => flushSync(() => setSent(state));
	const [listed, setListed] = useState(false);
	rows = (shown) => flushSync(() => setListed(shown));
	const [hidden, setHidden] = useState(false);
	hideRows = (next) => flushSync(() => setHidden(next));
	const [state, setState] = useState<Parameters<NoticesPage["surface"]>[0]>("shown");
	surface = (next) => flushSync(() => setState(next));
	return (
		<>
			{state !== "gone" && <Surface shown={state === "shown"} />}
			{listed && (
				<SurfaceScope hidden={hidden} returnTo="act">
					<Rows />
				</SurfaceScope>
			)}
			{acting && <Acts />}
			{rejoining !== "gone" && (
				<Rejoin projection={projection} directory={directory} hidden={rejoining === "hidden"} />
			)}
			{linked && <LinksCard />}
			{carded && <RoomCard projection={projection} directory={directory} />}
			{sent != null && <Unsent state={sent} />}
			<OpsHead cap="listeners">Listeners</OpsHead>
			<ul>
				<JoinRefusal onCard={null} />
			</ul>
			<Toasts toasts={useRoomsState((held) => held.toasts)} />
		</>
	);
}

const page: NoticesPage = {
	surface: (state) => surface(state),
	answer: (why) => answer(why),
	settle: (why) => act.reject(new Error(why)),
	rows: (shown) => rows(shown),
	hideRows: (hidden) => hideRows(hidden),
	refuseRows: (why) => {
		leave.reject(new Error(why));
		invitation.resolve(why);
	},
	acts: (shown) => acts(shown),
	refuseActs: (why) => {
		for (const act of asked) act.reject(new Error(why));
		asked = [];
	},
	refuseOps: (why) => store.setOpsRefused(projection, "listeners", why),
	raise: (text) => toast(projection, "failure", text),
	keepJoin: () =>
		keepRefusedJoin(projection, { directory: "directory", room: "plans", asked: null, text: "The route broke." }),
	retried: (opened) => retry.resolve(opened),
	unsent: (state) => unsent(state),
	card: (shown) => card(shown),
	links: (shown) => links(shown),
	rejoin: (state) => rejoin(state),
	left: 0,
	pressed: [],
	shows: 0,
};
// The operations links read what they are given through the Rust application.
await loadApplication(fetch("/rooms.wasm"));
Object.assign(globalThis, { notices: page });

createRoot(document.getElementById("app")!).render(
	<RoomsProjectionProvider value={projection}>
		<RoomsBrowserProvider value={browser}>
			<RoomsSessionProvider value={session}>
				<ModalProvider>
					<Page />
				</ModalProvider>
			</RoomsSessionProvider>
		</RoomsBrowserProvider>
	</RoomsProjectionProvider>,
);
