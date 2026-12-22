// The page `notices_proof.ts` drives: the shipped notices, a refused join and
// two surfaces that can leave before their answer arrives.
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
import { toast } from "../../web/ui/store/chrome.ts";
import { PageProjection } from "../../web/ui/store/projection.ts";
import { Toasts } from "../../web/ui/Toast.tsx";
import { fakeHandle } from "../support/managed_link.ts";

export interface NoticesPage {
	/** Put a surface on the page, keep it mounted but closed, or take it off. */
	surface(state: "shown" | "closed" | "gone"): void;
	/** Answer through `useSayLate`. */
	answer(why: string): void;
	/** Settle the act the surface's button started. */
	settle(why: string): void;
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
let act = Promise.withResolvers<void>();
let retry = Promise.withResolvers<boolean>();
const session = fakeHandle<Parameters<typeof RoomsSessionProvider>[0]["value"]>({
	retryJoin: () => (retry = Promise.withResolvers<boolean>()).promise,
});
const browser = fakeHandle<Parameters<typeof RoomsBrowserProvider>[0]["value"]>({
	showActiveConversation: () => {
		page.shows++;
		return Promise.resolve();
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

function Page() {
	const [state, setState] = useState<Parameters<NoticesPage["surface"]>[0]>("shown");
	surface = (next) => flushSync(() => setState(next));
	return (
		<>
			{state !== "gone" && <Surface shown={state === "shown"} />}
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
