// Shows the app over an open session: binds the session to what the page
// draws, then draws it.
import { managedSessionText as managedText } from "../../../../lib/text/managed_session.ts";
import { ModalProvider } from "../../behavior/modal.ts";
import { pagePath } from "../../browser/base_path.ts";
import { prefetch } from "../../behavior/lazy.ts";
import { noteBootPhase } from "../../browser/opening_note.ts";
import type { RoomsBrowserController } from "../../controller/browser.ts";
import type { RoomsSessionController } from "../../controller/session.ts";
import { loadOpsPage } from "../../ops/loads.ts";
import type { RoomsPage } from "../../page.ts";
import { dmFrom } from "../../server/dm_transport.ts";
import { openServedDirectory, showServedDirectory, startLocalRooms } from "../../server/served_directory.ts";
import { ManagedSessionProvider } from "../../session/managed/context.tsx";
import { createManagedController } from "../../session/managed/controller.ts";
import { presentationFiles } from "../../session/managed/lines/files.ts";
import { ManagedHistory } from "../../session/managed/lines/history.ts";
import { openOver, presentSession } from "../../session/managed/open.ts";
import { ManagedProjection } from "../../session/managed/projection.ts";
import type { ManagedRoomsSession } from "../../session/managed/session.ts";
import type { BuildReload } from "../../store/build_reload.ts";
import type { Screen } from "./screen.tsx";
import type { Report } from "./trouble.ts";

interface Showing {
	readonly page: RoomsPage;
	readonly browser: RoomsBrowserController;
	readonly screen: Screen;
	readonly report: Report;
	readonly buildReload: BuildReload | null;
	readonly session: ManagedRoomsSession;
	/** Whether the session is this browser's own. */
	readonly local: boolean;
}

/** An app that does not open closes its session, so nothing dials behind it. */
export async function showApp(
	{ page, browser, screen, report, buildReload, session, local }: Showing,
): Promise<void> {
	let stopPresenting = () => {};
	await openOver(session, () => stopPresenting(), async () => {
		if (local && session.current != null) {
			const { connection } = session.current.intent;
			const asked = dmFrom(new URLSearchParams(location.search), connection);
			if (asked !== connection) await session.actions.run("chooseConnection", [asked]);
		}
		stopPresenting = presentSession(page, session, report);
		noteBootPhase(local ? "rooms" : "session");
		// The app downloads beside the rest of this, so one opening screen covers both.
		const app = import("../App.tsx");
		// tolerant: the await below reports a failure. This only keeps one that comes first from counting as unhandled.
		app.catch(() => {});
		if (pagePath().startsWith("/ops")) prefetch(loadOpsPage);
		const history = new ManagedHistory(page, session, report);
		if (session.link != null) {
			session.onRelink(() => history.relink());
			// A link that returns may return to a server with a new build.
			if (buildReload != null) session.onRelink(() => buildReload.check());
		}
		const files = presentationFiles(page.projection);
		history.bindFiles(files);
		const projection = new ManagedProjection(
			page,
			session,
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
		const controller: RoomsSessionController = createManagedController(
			page,
			browser,
			session,
			files,
			history,
			() => selfLocator,
		);
		if (local) {
			selfLocator = await startLocalRooms(page, session, servedDirectory, report);
			if (session.current?.intent.directories.length === 0) {
				await openServedDirectory(page, session, controller, await servedDirectory, report);
			}
		}
		history.start();
		session.bindPresentation(async () => {
			stopPresenting();
			stopProjection();
			files.close();
			await history.close();
		});
		const { App, bindRoomsRouting } = await app;
		bindRoomsRouting(page);
		screen.show(
			<ManagedSessionProvider value={session}>
				<ModalProvider key="established-session">
					<App session={controller} unsavedForms={page.unsavedForms} />
				</ModalProvider>
			</ManagedSessionProvider>,
		);
	});
}
