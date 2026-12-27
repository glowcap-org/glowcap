// The page's async graphs, named once so a prefetch and the part it is for load
// the same module. Each function is the one import() for that wait.

import { createElement, type FunctionComponent, use } from "react";
import type { OperationsCapability } from "./application_data.ts";

const failed = new Set<() => void>();

/** Forget every load that failed, so the part that needed it asks again. A
 * boundary calls this as its reader asks to try again. */
export function forgetFailedLoads(): void {
	for (const forget of failed) forget();
	failed.clear();
}

/** A load asked for once and kept. A failed one stays the answer until
 * `forgetFailedLoads`, and the ask after that fetches again. */
export function kept<T>(load: () => Promise<T>): () => Promise<T> {
	let held: Promise<T> | null = null;
	return () => {
		held ??= load().catch((cause: unknown) => {
			failed.add(() => {
				held = null;
			});
			throw cause;
		});
		return held;
	};
}

/** A part that arrives with its chunk, drawn under a `Suspense`. React's
 * `lazy()` keeps a failed load for the life of the page. This one is asked
 * for again once its boundary's reader tries again. */
export function arriving<P extends object>(
	load: () => Promise<{ default: FunctionComponent<P> }>,
): FunctionComponent<P> {
	const part = kept(load);
	return function Arriving(props: P) {
		return createElement(use(part()).default, props);
	};
}

/** Hold a download whose failure this call must not explain. Hover prefetch
 * and an abandoned parallel import are not this page's opening. A required
 * load is the one that can stamp the opening screen lost. */
export function prefetch(load: () => Promise<unknown>): void {
	// tolerant: a failed prefetch loses only the head start; the load that needs the module reports its own failure.
	void load().then(() => {}, () => {});
}

export function loadSessionSetup(): Promise<typeof import("./panes/SessionSetup.tsx")> {
	return import("./panes/SessionSetup.tsx");
}

export function loadSavedWorkspaces(): Promise<typeof import("./panes/SavedWorkspaces.tsx")> {
	return import("./panes/SavedWorkspaces.tsx");
}

export function loadServerOffer(): Promise<typeof import("./panes/ServerOffer.tsx")> {
	return import("./panes/ServerOffer.tsx");
}

export function loadEstablished(): Promise<typeof import("./established.tsx")> {
	return import("./established.tsx");
}

export function loadSettingsHoldings() {
	return import("./settings/Holdings.tsx").then((module) => ({ default: module.Holdings }));
}

/** The Connection tab, which loads inside the open dialog as its siblings do. */
export function loadSettingsConnection() {
	return import("./settings/Connection.tsx").then((module) => ({ default: module.ConnectionSettings }));
}

export function loadSettingsSession() {
	return import("./settings/Session.tsx").then((module) => ({ default: module.SessionSettings }));
}

/** The conversation card's body, which loads inside its open dialog. */
export function loadConvBody() {
	return import("./cards/ConvBody.tsx").then((m) => ({ default: m.ConvBody }));
}

/** What reads the operator's lists, which waits for a session that holds an
 * operator link to read one. */
export function loadOperatorReader(): Promise<typeof import("./session/managed/operator_reader.ts")> {
	return import("./session/managed/operator_reader.ts");
}

export function loadOpsPage(): Promise<typeof import("./ops/OpsPage.tsx")> {
	return import("./ops/OpsPage.tsx");
}

/** The views of the objects a line links, which wait for the first such line. */
export function loadLiveLine(): Promise<typeof import("./live/LiveLine.tsx")> {
	return import("./live/LiveLine.tsx");
}

/** What Help's tabs say, which loads inside its open dialog. */
export function loadHelpPanel() {
	return import("./panes/HelpPanel.tsx").then((m) => ({ default: m.HelpPanel }));
}

export function loadKitchen(): Promise<typeof import("./KitchenBundle.tsx")> {
	return import("./KitchenBundle.tsx");
}

export function loadListenersPane() {
	return import("./ops/Listeners.tsx").then((m) => ({ default: m.ListenersPane }));
}

export function loadIrcPane() {
	return import("./ops/Gateway.tsx").then((m) => ({ default: m.GatewayPane }));
}

export function loadPeeringPane() {
	return import("./ops/Peering.tsx").then((m) => ({ default: m.PeeringPane }));
}

/** A conversation's agent session chips, once it holds a bot's turn. */
export function loadSessionChips() {
	return import("./live/SessionChips.tsx").then((m) => ({ default: m.SessionChips }));
}

/** A direct line's reconnect, for the two places that offer it. */
export function loadDirectReconnect(): Promise<typeof import("./panes/DirectReconnect.tsx")> {
	return import("./panes/DirectReconnect.tsx");
}

/** The opened view of a live object, with the kinds it draws. */
export function loadLiveOpened() {
	return import("./live/LiveOpened.tsx");
}

export function loadTracePane() {
	return import("./ops/Trace.tsx").then((m) => ({ default: m.TracePane }));
}

export function loadOperatorBody() {
	return import("./ops/Operator.tsx").then((m) => ({ default: m.OperatorBody }));
}

export function loadDeployment() {
	return import("./ops/Deployment.tsx").then((m) => ({ default: m.Deployment }));
}

export function loadDiagnosticsPane() {
	return import("./ops/Diagnostics.tsx").then((m) => ({ default: m.DiagnosticsPane }));
}

/** The chunk that draws one capability's pane. */
export function loadOpsPane(cap: OperationsCapability): Promise<unknown> {
	switch (cap) {
		case "listeners":
			return loadListenersPane();
		case "irc":
			return loadIrcPane();
		case "peering":
			return loadPeeringPane();
		case "trace":
			return loadTracePane();
		case "operator":
			return loadOperatorBody();
		case "diagnostics":
			return loadDiagnosticsPane();
	}
}
