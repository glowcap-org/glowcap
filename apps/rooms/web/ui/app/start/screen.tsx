// The React root, and the two things it ever shows: a question asked before a
// session is open, and then the app.
import { invariant } from "../../../../lib/invariant.ts";
import { type ReactNode, StrictMode, useLayoutEffect } from "react";
import { createRoot } from "react-dom/client";
import { handOffNow, handOffWhen } from "../../browser/opening_screen.ts";
import { type AppActs, AppActsProvider } from "../../state/app_acts.ts";
import { RoomsStoreProvider } from "../../state/use_state.ts";
import type { RoomsStore } from "../../state/store.ts";
import * as state from "../../state/all.ts";

export interface Screen {
	/** Show what a person must answer before a session opens. The opening screen
	 * goes at once. */
	ask(question: ReactNode): void;
	/** Show the app. The opening screen goes once the open room has rejoined. */
	show(app: ReactNode): void;
}

/** Whether the room this tab has open is back, or never left: a room still
 * rejoining draws its log and members as they land, and the page would
 * rearrange itself under a reader who has just arrived. */
function rejoined(store: RoomsStore): boolean {
	const conv = state.activeConv(store);
	return conv?.type !== "room" || conv.membership.state !== "joining";
}

/** Runs `drawn` once its place is on the page. */
function Drawn({ drawn, children }: { drawn: () => void; children: ReactNode }) {
	useLayoutEffect(drawn, [drawn]);
	return children;
}

export function createScreen(store: RoomsStore, app: AppActs): Screen {
	const mount = document.getElementById("root");
	invariant(mount, "rooms: page.html is missing its #root element");
	const root = createRoot(mount, {
		// React's own error reporting, rather than the console it would otherwise
		// write to unattended. `onCaughtError` is what a boundary below already
		// handled; `onUncaughtError` is one that reached the top; `onRecoverableError`
		// is React repairing itself and worth seeing while developing.
		onUncaughtError: (error: unknown, info: { componentStack?: string }) =>
			console.error("rooms: nothing caught this render error:", error, info.componentStack),
		onCaughtError: (error: unknown) => console.warn("rooms: a boundary caught a render error:", error),
		onRecoverableError: (error: unknown) => console.warn("rooms: React recovered from:", error),
	});
	// A question may open the same error card the app opens, so both stand in
	// the same providers. Neither has the session's acts, which exist only
	// after a choice.
	const render = (children: ReactNode, drawn: () => void) =>
		root.render(
			<StrictMode>
				<Drawn drawn={drawn}>
					<RoomsStoreProvider value={store}>
						<AppActsProvider value={app}>
							{children}
						</AppActsProvider>
					</RoomsStoreProvider>
				</Drawn>
			</StrictMode>,
		);
	const appDrawn = () => handOffWhen(() => rejoined(store), (changed) => store.subscribe(changed));
	return {
		ask: (question) => render(question, handOffNow),
		show: (app) => render(app, appDrawn),
	};
}
