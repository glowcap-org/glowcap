// The page `notices_proof.ts` drives: the shipped notices, a refused join, the
// sidebar's rows, an operator page's head, and a surface that can close or
// leave before its answer arrives.
import { useState } from "react";
import { createRoot } from "react-dom/client";
import { flushSync } from "react-dom";
import { keepRefusedJoin } from "../../web/ui/admission_feedback.ts";
import { useAsyncAction } from "../../web/ui/async_action.ts";
import { RoomsBrowserProvider } from "../../web/ui/controller/browser.ts";
import { RoomsSessionProvider } from "../../web/ui/controller/session.ts";
import { RoomsProjectionProvider, useRoomsState } from "../../web/ui/hooks.ts";
import { useLateRefusal, useSayLate } from "../../web/ui/late_refusal.ts";
import { ModalProvider } from "../../web/ui/modal.ts";
import { JoinRefusal } from "../../web/ui/sidebar/JoinRefusal.tsx";
import { InviteRow, RoomRow } from "../../web/ui/sidebar/rows.tsx";
import { StandingMenu } from "../../web/ui/Standing.tsx";
import { RoomArchiveHistory } from "../../web/ui/cards/ArchiveHistory.tsx";
import { useRoomCapabilityActs } from "../../web/ui/room_capability_acts.ts";
import { OpsHead } from "../../web/ui/ops/Head.tsx";
import { dirId } from "../../web/ui/directory.ts";
import * as store from "../../web/ui/store.ts";
import { toast } from "../../web/ui/store/chrome.ts";
import { PageProjection } from "../../web/ui/store/projection.ts";
import { Toasts } from "../../web/ui/Toast.tsx";
import { OPEN_ROOM_POLICY } from "../../lib/room/policy.ts";
import { fakeHandle } from "../support/managed_link.ts";

export interface NoticesPage {
	/** Put a surface on the page, keep it mounted but closed, or take it off. */
	surface(state: "shown" | "closed" | "gone"): void;
	/** Answer through `useSayLate`. */
	answer(why: string): void;
	/** Settle the act the surface's button started. */
	settle(why: string): void;
	/** Put the sidebar's rows on the page, or take them off. */
	rows(shown: boolean): void;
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
	/** How many times the page left Operations for a conversation. */
	shows: number;
}

const projection = new PageProjection();
let surface: NoticesPage["surface"] = () => {};
let answer: NoticesPage["answer"] = () => {};
let rows: NoticesPage["rows"] = () => {};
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
	createRoomLink: () => answered(ask()),
	shareArchiveHistory: () => answered(ask()),
	retryJoin: () => (retry = Promise.withResolvers<boolean>()).promise,
});
const browser = fakeHandle<Parameters<typeof RoomsBrowserProvider>[0]["value"]>({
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
	);
	return <button type="button" id="act" onClick={() => void run.run()}>Act</button>;
}

const directory = dirId("directory");
store.openDir(projection, directory, "directory");
const room = store.ensureRoom(projection, directory, "lobby", { persistId: "lobby", policy: OPEN_ROOM_POLICY });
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
		</>
	);
}

function Page() {
	const [acting, setActing] = useState(false);
	acts = (shown) => flushSync(() => setActing(shown));
	const [listed, setListed] = useState(false);
	rows = (shown) => flushSync(() => setListed(shown));
	const [state, setState] = useState<Parameters<NoticesPage["surface"]>[0]>("shown");
	surface = (next) => flushSync(() => setState(next));
	return (
		<>
			{state !== "gone" && <Surface shown={state === "shown"} />}
			{listed && <Rows />}
			{acting && <Acts />}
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
	shows: 0,
};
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
