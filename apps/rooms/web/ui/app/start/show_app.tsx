// Shows the app over an open session: binds the session to what the page
// draws, then draws it.
import { sessionNotices } from "../../../../lib/text/session_notices.ts";
import { ModalProvider } from "../../behavior/modal.ts";
import { pagePath } from "../../browser/base_path.ts";
import { prefetch } from "../../behavior/lazy.ts";
import { noteBootPhase } from "../../browser/opening_note.ts";
import type { AppActs } from "../../state/app_acts.ts";
import type { SessionActs } from "../../session/acts.ts";
import { loadOpsPage } from "../../operations/loads.ts";
import type { RoomsTab } from "../../session/tab.ts";
import { dmFrom } from "../../server/dm_transport.ts";
import { openServedDirectory, showServedDirectory, startLocalRooms } from "../../session/served_directory.ts";
import { SessionProvider } from "../../session/context.tsx";
import { createSessionActs } from "../../session/create_session_acts.ts";
import { presentationFiles } from "../../session/lines/files.ts";
import { SessionHistory } from "../../session/lines/history.ts";
import { closingOnFailure, presentSession } from "../../session/open.ts";
import { StateWriter } from "../../session/state_writer.ts";
import type { RoomsSession } from "../../session/session.ts";
import type { BuildReload } from "../../state/view/build_reload.ts";
import type { Screen } from "./screen.tsx";
import type { Report } from "../../state/view/trouble.ts";

interface Showing {
	readonly tab: RoomsTab;
	readonly app: AppActs;
	readonly screen: Screen;
	readonly report: Report;
	readonly buildReload: BuildReload | null;
	readonly session: RoomsSession;
	/** Whether the session is this browser's own. */
	readonly local: boolean;
}

/** An app that does not open closes its session, so nothing dials behind it. */
export async function showApp(
	{ tab, app, screen, report, buildReload, session, local }: Showing,
): Promise<void> {
	let stopPresenting = () => {};
	await closingOnFailure(session, () => stopPresenting(), async () => {
		if (local && session.current != null) {
			const { connection } = session.current.intent;
			const asked = dmFrom(new URLSearchParams(location.search), connection);
			if (asked !== connection) await session.requests.run("chooseConnection", [asked]);
		}
		stopPresenting = presentSession(tab, session, report);
		noteBootPhase(local ? "rooms" : "session");
		// The app downloads beside the rest of this, so one opening screen covers both.
		const appCode = import("../App.tsx");
		// tolerant: the await below reports a failure. This only keeps one that comes first from counting as unhandled.
		appCode.catch(() => {});
		if (pagePath().startsWith("/ops")) prefetch(loadOpsPage);
		const history = new SessionHistory(tab, session, report);
		if (session.link != null) {
			session.onRelink(() => history.relink());
			// A link that returns may return to a server with a new build.
			if (buildReload != null) session.onRelink(() => buildReload.check());
		}
		const files = presentationFiles(tab.store);
		history.bindFiles(files);
		const writer = new StateWriter(
			tab,
			session,
			files,
			() => history.refresh(),
			(key) => history.unavailable(key),
		);
		const stopWriting = writer.bind();
		let selfLocator: string | null = null;
		const servedDirectory = showServedDirectory(tab).catch((error) => {
			report(sessionNotices.roomsServer, error);
			return null;
		});
		const acts: SessionActs = createSessionActs(
			tab,
			app,
			session,
			files,
			history,
			() => selfLocator,
		);
		if (local) {
			selfLocator = await startLocalRooms(tab, session, servedDirectory, report);
			if (session.current?.intent.directories.length === 0) {
				await openServedDirectory(tab, session, acts, await servedDirectory, report);
			}
		}
		history.start();
		session.bindPresentation(async () => {
			stopPresenting();
			stopWriting();
			files.close();
			await history.close();
		});
		const { App, bindRoomsRouting } = await appCode;
		bindRoomsRouting(tab);
		screen.show(
			<SessionProvider value={session}>
				<ModalProvider key="established-session">
					<App acts={acts} unsavedForms={tab.unsavedForms} />
				</ModalProvider>
			</SessionProvider>,
		);
	});
}
