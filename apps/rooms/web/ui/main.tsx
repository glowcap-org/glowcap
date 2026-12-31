// The Rooms page entry, bundled to /page.js by rooms-web. Rust Wasm
// admits durable startup choices. This module mounts their React projection.
//
// Rust owns local and attached session execution. React renders their shared
// presentation without opening a second Host or owning session state.
//
// One thing ends here. The screen page.html has been holding up since the first
// parse is handed over by `boot.ts`, and that call comes last, because reaching
// it is also how this module reports that the bundle arrived at all.

import { invariant } from "../../lib/invariant.ts";
import { bootCodeMissing } from "../../lib/text/boot.ts";
import { managedSessionText as managedText } from "../../lib/text/managed_session.ts";
import { type ReactNode, StrictMode, useLayoutEffect } from "react";
import { createRoot } from "react-dom/client";
import { addressOfActive, navigateTo, standOnActive } from "./page/routing_api.ts";
import {
	loadEstablished,
	loadOpsPage,
	loadSavedWorkspaces,
	loadServerOffer,
	loadSessionSetup,
	prefetch,
} from "./page/chunks.ts";
import {
	handOffNow,
	handOffWhenReady,
	markAssembled,
	pageDidNotOpen,
	standAtFrontOfPrivilegedAddress,
	startOpeningMark,
} from "./page/boot.ts";
import { clearBootDelay, noteBootDelay, noteBootPhase } from "./page/boot_note.ts";
import { keepsTyped } from "./page/page_navigation.ts";
import { refusePageScaling } from "./behavior/gestures.ts";
import { refuseStrayFiles } from "./composer/files.ts";
import { RoomsPage } from "./page.ts";
import { bindNetwork, bindTabVisibility, RoomsProjectionProvider } from "./hooks.ts";
import { dmFrom } from "./server/dm_transport.ts";
import {
	ManagedSessionStartupFailure,
	openManagedSession,
	type OpenOrigin,
	openOver,
	presentSession,
} from "./session/managed/open.ts";
import { ManagedSessionProvider } from "./session/managed/context.tsx";
import type { ManagedRoomsSession } from "./session/managed/session.ts";
import { ManagedProjection } from "./session/managed/projection.ts";
import { presentationFiles } from "./session/managed/lines/files.ts";
import { createManagedController } from "./session/managed/controller.ts";
import { ManagedHistory } from "./session/managed/lines/history.ts";
import * as application from "./application.ts";
import { RoomsBrowserProvider } from "./controller/browser.ts";
import { createRoomsBrowserController, setupRefusal } from "./controller/create_browser.ts";
import {
	coldWorkspace,
	forgetWorkspaceResume,
	pinnedWorkspace,
	pinWorkspace,
	recordWorkspaceChoice,
	rememberOpenWorkspace,
	resumeWorkspaceIntent,
	syncWorkspaceReset,
	workspaceChosen,
} from "./rooms/workspace_choice.ts";
import { finishBrowserDataDeletion, reloadWhenAnotherTabDeletes } from "./controller/browser_data.ts";
import { ModalProvider } from "./behavior/modal.ts";
import type { RoomsSessionController } from "./controller/session.ts";
import { failureView, LocalRefusal, refusalText, renderFailure } from "../../lib/text/failure.ts";
import * as store from "./store.ts";
import { bindViewPreferences } from "./page/view_preferences.ts";
import { bindGroundToConnections } from "./mycelium/link.ts";
import { watchDrops } from "./rooms/directory_drops.ts";
import { bindReloadToBuild, type BuildReload, pageReloadLoss } from "./page/build_reload.ts";
import { servedPageBuild } from "./page/served_build.ts";
import { pagePath, pathOffer, reloadPage } from "./page/page_base.ts";
import { chooseServer, serverInUse, serverOffer } from "./server/server_choice.ts";
import { serverName } from "./server/server_name.ts";
import { sessionOffer, withSessionOffer } from "./rooms/session_offer.ts";
import { reachesLocalNetwork } from "./server/local_network.ts";
import { openServedDirectory, showServedDirectory, startLocalRooms } from "./server/served_directory.ts";
import { savedWorkspaceTitle, sessionDidNotOpen } from "../../lib/text/session.ts";
import { settingsServerOffer, settingsServerRefused } from "../../lib/text/settings.ts";
import { roomsErrorIn } from "../../lib/error_codes.ts";

const page = new RoomsPage();
function report(source: string, error: unknown): void {
	// A journal row is a diagnostic, not an action that failed. A failure the
	// reader's words explain keeps them. One nothing explains is kept as said,
	// without advice to try again.
	const view = failureView(error);
	const reason = view.code === "unexpected" ? view.detail : renderFailure(view);
	store.noteTrouble(page.projection, source, reason);
}
// The threads under the page fade away while every connection is lost and
// grow back in when one returns. The binding lives as long as the page.
bindGroundToConnections(page.projection);
watchDrops(page.projection);
// A page whose server has moved to a new build reloads into it.
const build = servedPageBuild(document);
const reload: BuildReload | null = build == null
	? null
	: bindReloadToBuild(page.projection, build, pageReloadLoss(page));
// The stylesheet refuses page scaling everywhere the root's `touch-action` is
// honoured. This is WebKit's half, which arrives as its own gesture events.
refusePageScaling();
refuseStrayFiles();
bindTabVisibility(page.projection);
bindNetwork(page.projection);
const browser = createRoomsBrowserController(page, navigateTo, addressOfActive, () => openWorkspace("local"));
let openingWorkspace: ReturnType<typeof openManagedSession> | null = null;
let setupTarget: string | null = null;
let openedWorkspaceId: string | null = null;
function openWorkspace(selection: "saved" | "local" = "saved"): ReturnType<typeof openManagedSession> {
	const failed = (error: unknown, origin: OpenOrigin) => store.noteSessionOpenFailure(page.projection, error, origin);
	if (openingWorkspace != null) return openingWorkspace;
	// The session dials through this server for as long as the page lives, so
	// what the page says of its server is this one read.
	const server = serverInUse();
	page.projection.set({ server: server == null ? null : { ...server, directory: null } });
	return openingWorkspace = openManagedSession(report, selection, failed, setupTarget, server?.base).then(
		(opened) => {
			page.managedSession = opened.session;
			opened.session.openings.keepsPage = () => keepsTyped(page, standOnActive);
			openedWorkspaceId = opened.id;
			addEventListener("pagehide", () => {
				void opened.session.close().catch((error) =>
					store.noteTrouble(page.projection, managedText.workspaceShutdown, refusalText(error))
				);
			}, { once: true });
			return opened;
		},
	).catch((error) => {
		// A failed opening can be retried after its owner has retired. Failed
		// cleanup keeps the rejection so another Store cannot take its lock.
		if (!(error instanceof ManagedSessionStartupFailure)) openingWorkspace = null;
		throw error;
	});
}

const mount = document.getElementById("root");
invariant(mount, "rooms: page.html is missing its #root element");

/** The retry rhythm while the wasm runtime is fetched and instantiated: a
 * lost build race resolves in one beat, a server mid-rebuild in a few, and
 * the ceiling keeps a long outage from hammering it. After the slow mark the
 * opening screen says what it is waiting on, in place and in its own voice,
 * because the screen is already the page's face for this exact wait. */
const RUNTIME_RETRY_FLOOR_MS = 500;
const RUNTIME_RETRY_CEILING_MS = 5_000;
const RUNTIME_SLOW_AFTER_MS = 4_000;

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

/** Providers that live as long as this page, including establishment.
 * A session controller is not one of these: it exists only after a choice. */
function PageSurface({ children, established = false }: { children: ReactNode; established?: boolean }) {
	useLayoutEffect(() => {
		if (established) handOffWhenReady(page.projection);
		else handOffNow();
	}, [established]);
	return (
		<RoomsProjectionProvider value={page.projection}>
			<RoomsBrowserProvider value={browser}>
				{children}
			</RoomsBrowserProvider>
		</RoomsProjectionProvider>
	);
}

async function showSessionSetup(
	{ capability = "", error = "", recoveryError = "", contended = false, pin = pinnedWorkspace() } = {},
): Promise<void> {
	const [{ SessionSetup }, { SetupWorkspaceRows }] = await Promise.all([
		loadSessionSetup(),
		loadSavedWorkspaces(),
		markAssembled(),
	]);
	setupTarget = pin;
	root.render(
		<StrictMode>
			<PageSurface>
				<ModalProvider key="session-setup">
					<SessionSetup
						initialCapability={capability}
						initialError={error}
						initialPinUnavailable={contended}
						renderSavedWorkspaces={(controls) => (
							<SetupWorkspaceRows
								pin={pin}
								recoveryError={recoveryError}
								contended={contended}
								heldHere={() => openedWorkspaceId}
								onDeleted={(id) => {
									if (setupTarget === id) setupTarget = null;
								}}
								controls={controls}
							/>
						)}
					/>
				</ModalProvider>
			</PageSurface>
		</StrictMode>,
	);
}

/** Ask about a Rooms server this page's link offers, and take the offer out of
 * the address whatever the answer. A link never changes the server by itself. */
async function answerServerOffer(): Promise<void> {
	const offer = serverOffer(new URL(location.href));
	if (offer == null) return;
	globalThis.history.replaceState(globalThis.history.state, "", offer.rest);
	// An offer that is no server address is the link's defect, kept where
	// whoever is debugging the link looks, and the page opens as it would.
	if (offer.unreadable != null) {
		store.noteTrouble(page.projection, settingsServerOffer, `${settingsServerRefused} (${offer.unreadable})`);
	}
	const base = offer.base;
	if (base == null) return;
	const [{ ServerOffer }] = await Promise.all([loadServerOffer(), markAssembled()]);
	const use = await new Promise<boolean>((answer) => {
		root.render(
			<StrictMode>
				<PageSurface>
					<ServerOffer
						host={serverName(base)}
						local={reachesLocalNetwork(new URL(base))}
						onAnswer={answer}
					/>
				</PageSurface>
			</StrictMode>,
		);
	});
	// A choice this browser cannot keep would leave the page on another server.
	const refused = use ? chooseServer(base) : null;
	if (refused != null) throw refused;
}

async function awaitRuntime(boot: () => Promise<unknown>, reload: () => void): Promise<void> {
	let backoff = RUNTIME_RETRY_FLOOR_MS;
	let slow = false;
	let ready = false;
	let reason: string | null = null;
	const notice = setTimeout(() => {
		slow = true;
		noteBootDelay(reason, reload);
	}, RUNTIME_SLOW_AFTER_MS);
	try {
		while (!ready) {
			try {
				await boot();
				ready = true;
			} catch (err) {
				// Either the generated bindings or their Wasm can retire first.
				// A failed attempt owns one build check, even if both disappeared.
				const target = await build?.served();
				if (build != null && target != null && target !== build.current) build.reload(target, reload);
				console.error("rooms: the runtime did not come up, retrying:", err);
				reason = bootCodeMissing;
				if (slow) noteBootDelay(reason, reload);
				await new Promise((settle) => setTimeout(settle, backoff));
				backoff = Math.min(backoff * 2, RUNTIME_RETRY_CEILING_MS);
			}
		}
	} finally {
		clearTimeout(notice);
		if (slow) clearBootDelay();
	}
}

// Rust admits the workspace and selects the controller before a Host exists.
// Both local and attached sessions run on the Rust application Host.
async function start(): Promise<void> {
	// A static host can hand over a deep link. Restore its path and remove
	// an Attach offer in one history replacement, before waiting for the
	// runtime or storage. Only this invocation keeps the offer for setup.
	const address = new URL(location.href);
	const at = pathOffer(address);
	const attach = sessionOffer(at ?? address);
	const rest = attach?.rest ?? at;
	if (rest != null) globalThis.history.replaceState(globalThis.history.state, "", rest);
	startOpeningMark();
	noteBootPhase("peer");
	// Preserve a private session offer across both automatic and manual
	// recovery. The normal build watcher cannot restore this startup state.
	const reloadOpening = () => {
		if (attach != null) {
			const offered = withSessionOffer(new URL(location.href), attach.capability);
			globalThis.history.replaceState(globalThis.history.state, "", offered);
		}
		reloadPage();
	};
	await awaitRuntime(async () => {
		const path = document.documentElement.dataset.roomsWasm;
		invariant(path != null, "the Rooms page has no application module");
		// A missing bindings chunk can reject before the larger download ends.
		const controller = new AbortController();
		try {
			await application.loadApplication(fetch(path, { signal: controller.signal }));
		} finally {
			controller.abort();
		}
	}, reloadOpening);
	// Finish a previously requested deletion before opening workspace storage.
	const deleted = await finishBrowserDataDeletion();
	const resetProblem = syncWorkspaceReset();
	// Preferences bind after the deletion, so a deleting tab reads the empty
	// storage and nothing it held in memory is written back.
	const stopPreferences = bindViewPreferences(page.projection);
	addEventListener("pagehide", stopPreferences, { once: true });
	reloadWhenAnotherTabDeletes();
	// The server is fixed when the session opens, so a link's offer of one is
	// answered before session choice.
	await answerServerOffer();
	// Session choice must remain reachable before opening storage, including
	// when an obsolete schema refuses startup.
	if (attach != null || deleted != null || resetProblem != null) {
		standAtFrontOfPrivilegedAddress();
		await showSessionSetup({
			capability: attach?.capability,
			error: resetProblem == null ? deleted ?? "" : refusalText(resetProblem),
		});
		return;
	}
	const cold = coldWorkspace();
	if (cold !== null) {
		const refused = pinWorkspace(cold);
		if (refused) throw refused;
	}
	const requested = resumeWorkspaceIntent();
	if (requested == null && !workspaceChosen()) {
		standAtFrontOfPrivilegedAddress();
		await showSessionSetup();
		return;
	}
	let opened: Awaited<ReturnType<typeof openManagedSession>>;
	try {
		opened = await openWorkspace();
	} catch (error) {
		const refused = requested == null ? null : forgetWorkspaceResume();
		if (refused != null) report(savedWorkspaceTitle, refused);
		standAtFrontOfPrivilegedAddress();
		await showSessionSetup({
			recoveryError: setupRefusal(page.projection, error),
			contended: roomsErrorIn(error)?.code === "workspace-already-open",
			pin: requested ?? pinnedWorkspace(),
		});
		return;
	}
	const rememberFailure = (requested == null ? null : recordWorkspaceChoice(true) ?? forgetWorkspaceResume()) ??
		rememberOpenWorkspace();
	if (rememberFailure) store.toast(page.projection, "failure", refusalText(rememberFailure));
	const { session: managed, local } = opened;
	// A page that does not open closes its session, so nothing dials behind it.
	let stopOnFailure = () => {};
	await openOver(
		managed,
		() => stopOnFailure(),
		() => showEstablishedPage(managed, local, (stop) => stopOnFailure = stop),
	);
}

/** Present the session `managed` opened and render the page over it.
 * `presenting` hears how to stop the presentation as soon as it starts, so a
 * page that fails to open after that stops it. */
async function showEstablishedPage(
	managed: ManagedRoomsSession,
	local: boolean,
	presenting: (stop: () => void) => void,
): Promise<void> {
	if (local && managed.current != null) {
		const search = new URLSearchParams(location.search);
		const current = managed.current.intent;
		const connection = dmFrom(search, current.connection);
		if (connection !== current.connection) {
			await managed.actions.run("chooseConnection", [connection]);
		}
	}
	const stopPresenting = presentSession(page, managed, report);
	presenting(stopPresenting);
	noteBootPhase(local ? "rooms" : "session");
	const establishedUi = loadEstablished();
	// tolerant: the await below reports a failure. This only keeps one that comes first from counting as unhandled.
	establishedUi.catch(() => {});
	if (pagePath().startsWith("/ops")) prefetch(loadOpsPage);
	const history = new ManagedHistory(page, managed, report);
	if (managed.link != null) {
		managed.onRelink(() => history.relink());
		// A link that returns may return to a server with a new build.
		if (reload != null) managed.onRelink(() => reload.check());
	}
	const files = presentationFiles(page.projection);
	history.bindFiles(files);
	const projection = new ManagedProjection(
		page,
		managed,
		files,
		() => history.refresh(),
		(key) => history.unavailable(key),
	);
	const stopProjection = projection.bind();
	let selfLocator: string | null = null;
	const servedDirectory = showServedDirectory(page).catch((error) => {
		report(managedText.roomsServer, error);
		return null;
	});
	const session: RoomsSessionController = createManagedController(
		page,
		browser,
		managed,
		files,
		history,
		() => selfLocator,
	);
	if (local) {
		selfLocator = await startLocalRooms(page, managed, servedDirectory, report);
		if (managed.current?.intent.directories.length === 0) {
			await openServedDirectory(page, managed, session, await servedDirectory, report);
		}
	}
	history.start();
	managed.bindPresentation(async () => {
		stopPresenting();
		stopProjection();
		files.close();
		await history.close();
	});
	const { EstablishedSession, bindRoomsRouting } = await establishedUi;
	bindRoomsRouting(page);
	root.render(
		<StrictMode>
			<PageSurface established>
				<ManagedSessionProvider value={managed}>
					<ModalProvider key="established-session">
						<EstablishedSession session={session} unsavedForms={page.unsavedForms} />
					</ModalProvider>
				</ManagedSessionProvider>
			</PageSurface>
		</StrictMode>,
	);
}

void start().catch((error) => {
	console.error("rooms: opening failed:", error);
	// A Rooms refusal says what to do. Anything else gives a person nothing to
	// act on, so the page says so plainly and the console keeps the cause.
	const said = error instanceof LocalRefusal || roomsErrorIn(error) != null;
	const reason = said ? refusalText(error) : sessionDidNotOpen;
	// Forgetting this tab's session choice keeps its data and shows setup. A
	// tab that has chosen none has only the page to reload.
	pageDidNotOpen(
		reason,
		workspaceChosen()
			? () => {
				const refused = recordWorkspaceChoice(false);
				return refused == null ? null : refusalText(refused);
			}
			: null,
	);
});
