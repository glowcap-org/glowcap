// The page's async graphs, named once so every part that waits for a module
// asks for the same one. Each function is the one import() for that wait.
//
// A part is asked for when the reader opens it. A pointer passing over the way
// to a part, or focus moving across it, opens nothing and fetches nothing.

import { createElement, type FunctionComponent, use, useEffect, useSyncExternalStore } from "react";
import { LocalRefusal } from "../../../lib/text/failure.ts";

const failed = new Set<() => void>();
const lost = new WeakSet<object>();
const waiting = new Set<() => void>();
const landings = new Set<() => void>();
let forgotten = 0;

/** Forget every load that failed, so the part that needed it asks again. A
 * boundary calls this as its reader asks to try again. A browser fetches a
 * module again after a failed fetch. One that kept the failure instead answers
 * as before, and the same card comes back. */
export function forgetFailedLoads(): void {
	for (const forget of failed) forget();
	failed.clear();
	forgotten += 1;
	for (const again of waiting) again();
}

/** Whether `cause` is a download that did not arrive, as against a part that
 * broke while it drew. */
export function lostLoad(cause: unknown): boolean {
	return typeof cause === "object" && cause !== null && lost.has(cause);
}

/** A kept load, and what it brought once that is here. */
export interface Kept<T> {
	(): Promise<T>;
	landed(): T | undefined;
	/** Let the next ask fetch again after a failure. */
	forget(): void;
}

/** A load asked for once and kept. A failed one stays the answer until
 * `forgetFailedLoads`, and the ask after that fetches again. */
export function kept<T>(load: () => Promise<T>): Kept<T> {
	let held: Promise<T> | null = null;
	let here: T | undefined;
	const forget = () => {
		if (here === undefined) held = null;
	};
	const ask = () => {
		if (held != null) return held;
		const asked = load().then((value) => {
			here = value;
			// What `use` reads to draw a part that is here without waiting.
			Object.assign(asked, { status: "fulfilled", value });
			for (const landed of landings) landed();
			return value;
		}, (cause: unknown) => {
			if (typeof cause === "object" && cause !== null) lost.add(cause);
			failed.add(forget);
			throw cause;
		});
		held = asked;
		return asked;
	};
	return Object.assign(ask, { landed: () => here, forget });
}

/** Calls `again` each time the failed loads are forgotten, until the answer
 * is called. */
export function watchForgotten(again: () => void): () => void {
	waiting.add(again);
	return () => waiting.delete(again);
}

function watchLandings(landed: () => void): () => void {
	landings.add(landed);
	return () => landings.delete(landed);
}

/** What a kept load brought, and null until it arrives, whoever asked for it.
 * For a part that leaves its place empty when its download fails: it asks
 * again when the reader of any failed part does, and when it is next drawn. */
export function useArrived<T>(part: Kept<T>): T | null {
	const round = useSyncExternalStore(watchForgotten, () => forgotten);
	const here = useSyncExternalStore(watchLandings, part.landed);
	useEffect(() => prefetch(part), [part, round]);
	return here ?? null;
}

/** The part `of` a module, which arrives with it and is drawn under a
 * `Suspense`, or at once when the module is here. React's `lazy()` keeps a
 * failed load for the life of the page. This one is asked for again once its
 * boundary's reader tries again. */
export function arriving<M, P extends object>(
	load: Kept<M>,
	of: (module: M) => FunctionComponent<P>,
): FunctionComponent<P> {
	return function Arriving(props: P) {
		return createElement(of(use(load())), props);
	};
}

/** Start a load before the part it is for is drawn. */
export function prefetch(load: Kept<unknown>): void {
	// tolerant: a failed prefetch loses only the head start. It is forgotten, so the part fetches again and reports its own failure.
	load().catch(load.forget);
}

export function loadSessionSetup(): Promise<typeof import("../panes/SessionSetup.tsx")> {
	return import("../panes/SessionSetup.tsx");
}

export function loadSavedWorkspaces(): Promise<typeof import("../panes/SavedWorkspaces.tsx")> {
	return import("../panes/SavedWorkspaces.tsx");
}

export function loadServerOffer(): Promise<typeof import("../panes/ServerOffer.tsx")> {
	return import("../panes/ServerOffer.tsx");
}

export function loadEstablished(): Promise<typeof import("./established.tsx")> {
	return import("./established.tsx");
}

/** How the sidebar's rows make room. The lists work without it, so it comes once
 * they are drawn. */
export const loadRowHeights = kept(() => import("../sidebar/row_heights.ts"));

export const loadSettingsHoldings = kept(() => import("../settings/Holdings.tsx"));

/** The Connection tab, which loads inside the open dialog as its siblings do. */
export const loadSettingsConnection = kept(() => import("../settings/Connection.tsx"));

export const loadSettingsSession = kept(() => import("../settings/Session.tsx"));

/** The conversation card's body, which loads inside its open dialog. */
export function loadConvBody(): Promise<typeof import("../cards/ConvBody.tsx")> {
	return import("../cards/ConvBody.tsx");
}

/** The directory card's body, which loads inside its open dialog. */
export const loadDirectoryBody = kept(() => import("../cards/DirectoryBody.tsx"));

/** The member card's body, which loads inside its open dialog. */
export const loadMemberBody = kept(() => import("../cards/MemberBody.tsx"));

/** What reads the operator's lists, which waits for a session that holds an
 * operator link to read one. A download that did not arrive is refused in
 * the page's words, and the next read asks for it again. */
export function loadOperatorReader(): Promise<typeof import("../session/managed/operations/operator_reader.ts")> {
	return import("../session/managed/operations/operator_reader.ts").catch((cause: unknown) => {
		throw new LocalRefusal("part-not-loaded", { cause });
	});
}

export const loadOpsPage = kept(() => import("../ops/OpsPage.tsx"));

/** The views of the objects a line links, which wait for the first such line. */
export const loadLiveLine = kept(() => import("../live/LiveLine.tsx"));

/** What Help's tabs say, which loads inside its open dialog. */
export const loadHelpPanel = kept(() => import("../panes/HelpPanel.tsx"));

/** The rows of the unfinished changes, which load inside their open card. */
export const loadRecoveryList = kept(() => import("../panes/SessionRecoveryList.tsx"));

export const loadKitchen = kept(() => import("../gallery/KitchenBundle.tsx"));

export const loadListenersPane = kept(() => import("../ops/Listeners.tsx"));

export const loadIrcPane = kept(() => import("../ops/Gateway.tsx"));

export const loadPeeringPane = kept(() => import("../ops/Peering.tsx"));

/** A conversation's agent session chips, once it holds a bot's turn. */
export const loadSessionChips = kept(() => import("../live/SessionChips.tsx"));

/** The list of a direct line's sessions, once its reader opens it. */
export const loadDirectSessions = kept(() => import("../live/DirectConversationSessions.tsx"));

/** The form that writes an introduction, once its reader asks to edit it. */
export const loadIntroductionForm = kept(() => import("../cards/IntroductionForm.tsx"));

/** The form that chooses a name, for an act that needs one. */
export const loadNameForm = kept(() => import("../panes/NameForm.tsx"));

/** The form that chooses a Rooms server and the act that removes a chosen one, in
 * the dialog that asks for one. */
export const loadServerChoice = kept(() => import("../settings/ServerChoice.tsx"));

/** The opened view of a live object, with the kinds it draws. */
export const loadLiveOpened = kept(() => import("../live/LiveOpened.tsx"));

export const loadTracePane = kept(() => import("../ops/Trace.tsx"));

export const loadOperatorBody = kept(() => import("../ops/Operator.tsx"));

export const loadDeployment = kept(() => import("../ops/Deployment.tsx"));

/** How the deployment stands, for the door to it. */
export const loadDeploymentStanding = kept(() => import("../ops/deployment/Standing.tsx"));

export const loadDiagnosticsPane = kept(() => import("../ops/Diagnostics.tsx"));
