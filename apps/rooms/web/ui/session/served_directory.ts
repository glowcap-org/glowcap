// The Rooms server a page uses, as the page shows it: the directory a blank
// address means, the relay that carries a local session's Rooms, and the
// served directory a new local session opens in.
import { sessionNotices } from "../../../lib/text/session_notices.ts";
import { NO_SERVER, roomsErrorIn } from "../../../lib/error_codes.ts";
import type { RoomsTab } from "./tab.ts";
import type { RoomsSession } from "./session.ts";
import type { SessionActs } from "./acts.ts";
import { membershipStatus } from "./rooms/membership_status.ts";
import { relayAway, type RoomsStore } from "../state/store.ts";
import { probeOutcome } from "../server/server_probe.ts";

type Report = (source: string, error: unknown) => void;

/** Read the directory the page's Rooms server names, and return it. Null with
 * no server. */
export async function showServedDirectory(tab: RoomsTab): Promise<string | null> {
	await readServedDirectory(tab.store);
	return tab.store.get().server?.directory ?? null;
}

/** The read asked for last. One that ends after a later one was asked for is out
 * of date, so only the last is kept. */
let lastRead = 0;

/** Ask the server which directory it serves, and keep what it said. It is read
 * as the page opens, once a server that was not answering is reached, while
 * its card shows it away, and when a reader asks again, so a blank
 * address finds it without a reload. A server reset while the page was open
 * comes back with another. */
export async function readServedDirectory(store: RoomsStore): Promise<void> {
	const held = store.get().server;
	if (held == null) return;
	const turn = ++lastRead;
	const read = await probeOutcome(held.base);
	const now = store.get().server;
	if (turn !== lastRead || now?.base !== held.base) return;
	const said = read.kind === "said" ? read.said : null;
	// A read that failed leaves the directory an earlier one named.
	const directory = said?.kind === "answers" ? said.directory : said?.kind === "elsewhere" ? null : now.directory;
	store.set({ server: { ...now, directory, read } });
}

/** Start a local session's Rooms over the server in use, and return this
 * browser's address, or null with no Rooms server. The relay's state is a
 * fact on the page, and its reasons go to the trouble journal. */
export async function startLocalRooms(
	tab: RoomsTab,
	session: RoomsSession,
	discovery: Promise<string | null>,
	report: Report,
): Promise<string | null> {
	const server = tab.store.get().server;
	let locator: string | null = null;
	try {
		locator = await session.application.startRooms(
			membershipStatus(tab.store, report, (id, error) => session.requests.registrationReported(id, error)),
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
	tab.store.set({ relay: "connecting" });
	await session.application.observeRelay((reason: string | null) => {
		// Every seat retries on its own, so the journal records a change of
		// reason once rather than every attempt.
		const was = tab.store.get().relay;
		if (reason == null ? was === "reached" : relayAway(was) && was.away === reason) return;
		if (reason != null) report(sessionNotices.roomsServer, reason);
		tab.store.set({ relay: reason == null ? "reached" : { away: reason } });
		if (reason == null) {
			// Let front discovery finish before asking again.
			void discovery.then(async (directory) => {
				if (directory == null || relayAway(was)) await readServedDirectory(tab.store);
			}).catch((error) => report(sessionNotices.roomsServer, error));
		}
	});
	return locator;
}

/** Open a session that holds no directory in the served one, without
 * claiming a nickname, and take it as home. A session that holds any keeps
 * its own, and the join card offers the served one. */
export async function openServedDirectory(
	tab: RoomsTab,
	session: RoomsSession,
	acts: SessionActs,
	served: string | null,
	report: Report,
): Promise<void> {
	if (served == null || session.current?.intent.directories.length !== 0) return;
	tab.store.set({ openingDirectory: true });
	const reason = await acts.reachDirectory("", { kind: "none" });
	tab.store.set({ openingDirectory: false });
	if (reason !== "") report(sessionNotices.roomsConnection, reason);
}
