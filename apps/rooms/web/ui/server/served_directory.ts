// The Rooms server a page uses, as the page shows it: the directory a blank
// address means, the relay that carries a local session's Rooms, and the
// served directory a new local session opens in.
import { managedSessionText as managedText } from "../../../lib/text/managed_session.ts";
import { NO_SERVER, roomsErrorIn } from "../../../lib/error_codes.ts";
import type { RoomsPage } from "../page.ts";
import type { ManagedRoomsSession } from "../session/managed/session.ts";
import type { RoomsSessionController } from "../controller/session.ts";
import { membershipStatus } from "../session/managed/rooms/membership_status.ts";
import { type PageProjection, relayAway } from "../store/projection.ts";
import { serverInUse } from "./server_choice.ts";
import { probeOutcome } from "./server_probe.ts";

type Report = (source: string, error: unknown) => void;

/** Show the Rooms server this browser uses and the directory it names, and
 * return that directory. The server is the one this device chose, else the
 * one that sent this page. A static host is no server, so with no choice
 * there is none. */
export async function showServedDirectory(page: RoomsPage): Promise<string | null> {
	const server = serverInUse();
	page.projection.set({ server: server == null ? null : { ...server, directory: null } });
	if (server == null) return null;
	await readServedDirectory(page.projection);
	return page.projection.get().server?.directory ?? null;
}

/** The read asked for last. One that ends after a later one was asked for is out
 * of date, so only the last is kept. */
let lastRead = 0;

/** Ask the server which directory it serves, and keep what it said. It is read
 * as the page opens, once a server that was not answering is reached, while
 * its card shows it away, and when a reader asks again, so a blank
 * address finds it without a reload. A server reset while the page was open
 * comes back with another. */
export async function readServedDirectory(projection: PageProjection): Promise<void> {
	const held = projection.get().server;
	if (held == null) return;
	const turn = ++lastRead;
	const read = await probeOutcome(held.base);
	const now = projection.get().server;
	if (turn !== lastRead || now?.base !== held.base) return;
	const said = read.kind === "said" ? read.said : null;
	// A read that failed leaves the directory an earlier one named.
	const directory = said?.kind === "answers" ? said.directory : said?.kind === "elsewhere" ? null : now.directory;
	projection.set({ server: { ...now, directory, read } });
}

/** Start a local session's Rooms over the server in use, and return this
 * browser's address, or null with no Rooms server. The relay's state is a
 * fact on the page, and its reasons go to the trouble journal. */
export async function startLocalRooms(
	page: RoomsPage,
	managed: ManagedRoomsSession,
	discovery: Promise<string | null>,
	report: Report,
): Promise<string | null> {
	const server = page.projection.get().server;
	let locator: string | null = null;
	try {
		locator = await managed.application.startRooms(
			membershipStatus(page.projection, report, (id, error) => managed.actions.registrationReported(id, error)),
		);
	} catch (error) {
		// Relay-only messages keep this browser's address off WebRTC, so a page
		// with no Rooms server has no address to give. That is the page's state,
		// not trouble: it stays open, and Settings is where a server is chosen.
		// Anything else is the failure it is.
		if (server != null || roomsErrorIn(error)?.code !== NO_SERVER) throw error;
	}
	// A page with no Rooms server registers nowhere, so it has no relay state.
	if (server == null) return locator;
	page.projection.set({ relay: "connecting" });
	await managed.application.observeRelay((reason: string | null) => {
		// Every seat retries on its own, so the journal records a change of
		// reason once rather than every attempt.
		const was = page.projection.get().relay;
		if (reason == null ? was === "reached" : relayAway(was) && was.away === reason) return;
		if (reason != null) report(managedText.roomsServer, reason);
		page.projection.set({ relay: reason == null ? "reached" : { away: reason } });
		if (reason == null) {
			// Let front discovery finish before asking again.
			void discovery.then(async (directory) => {
				if (directory == null || relayAway(was)) await readServedDirectory(page.projection);
			}).catch((error) => report(managedText.roomsServer, error));
		}
	});
	return locator;
}

/** Open a session that holds no directory in the served one, without
 * claiming a nickname, and take it as home. A session that holds any keeps
 * its own, and the join card offers the served one. */
export async function openServedDirectory(
	page: RoomsPage,
	managed: ManagedRoomsSession,
	session: RoomsSessionController,
	served: string | null,
	report: Report,
): Promise<void> {
	if (served == null || managed.current?.intent.directories.length !== 0) return;
	page.projection.set({ openingDirectory: true });
	const reason = await session.reachDirectory("", { kind: "none" });
	page.projection.set({ openingDirectory: false });
	if (reason !== "") report(managedText.roomsConnection, reason);
}
