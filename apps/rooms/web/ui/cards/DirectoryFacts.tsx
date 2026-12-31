// What a directory says about itself: the three answers a locator raises and a
// name cannot settle.
//
// The third one is the one people are surprised by. A name here is granted by
// the directory for the length of a connection and taken back when it ends, so
// the name you go by on one is not a name you own anywhere else.

import type { DirView, SessionPhase } from "../state/rooms/directory.ts";
import { useSession } from "../session/context.tsx";
import { type DirConnection, dirConnection, directoryDmBlocked } from "../content/text.ts";
import { Said } from "../controls/Said.tsx";
import { directoryConnection, factYourName, memberDirectMessages } from "../../../lib/text/conversation.ts";
import {
	directoryNameNotGranted,
	directoryNoNameYet,
	directoryReachable,
	directoryRoomsCount,
	directoryRoomsNone,
	directoryRoomsYouAreIn,
} from "../../../lib/text/directory_facts.ts";

/** Whether anyone can message you on this directory, which takes a name it
 * granted and a connection to it.
 *
 * The person card asks this too, about the reader on the directory it is
 * reading them through. One answer, because two would drift and the drift would
 * be a card telling somebody they are reachable while the directory is not
 * connected. */
export function dmSaid(dir: DirView) {
	if (dir.nick === "") return directoryNoNameYet;
	return dir.session === "connected" ? directoryReachable : directoryDmBlocked(dir.session);
}

export function grantedNameSaid(nick: string | undefined): string {
	return nick == null || nick === "" ? directoryNameNotGranted : nick;
}

/** How a directory is doing and why. A connection that broke says so in an
 * error's words, which can be copied. One on its way says what it is doing. */
export function ConnectionFact({ session, said }: { session: SessionPhase; said: DirConnection }) {
	return (
		<>
			<span className={"dot " + session} aria-hidden="true" />
			{said.said}
			<Said className="dirfact-why" kind="warning" announced={false} copies={session !== "connecting"}>
				{said.why}
			</Said>
		</>
	);
}

export function DirectoryFacts({ dir, rooms }: { dir: DirView; rooms: number }) {
	// The same derivation the rows on this directory read, so a reader comparing
	// the two is comparing two readings of one connection rather than two
	// opinions about it. The route is this card's alone: a row has no room for
	// it, and this is the surface that is about the directory.
	const connection = dirConnection(dir.session, dir.statusText, dir.transport, useSession().local);
	return (
		<dl className="dirfacts">
			<dt>{directoryConnection}</dt>
			<dd>
				{
					/* And what it is doing, whenever it is doing something worth
					    saying. A row on this directory carries the phase, because a
					    narrow caption line has room for that beside the name it also
					    has to carry. The sentence is the half that needs a surface of
					    its own.

					    It is said at every phase, because the net layer writes these
					    for a healthy session too, reaching a locator or entering a
					    room, and this card is the one surface that is about this
					    directory rather than about the reader. */
				}
				<ConnectionFact session={dir.session} said={connection} />
				{connection.route !== "" && <span className="dirfact-why" id="dirfactRoute">{connection.route}</span>}
			</dd>
			<dt>{factYourName}</dt>
			<dd>{grantedNameSaid(dir.nick)}</dd>
			{
				/* Whether anyone can message you here, which is the next question a
				    granted name raises and the one this row answers. Being
				    reachable is a registration this directory can refuse, and a
				    refused one leaves this window in every roster looking ordinary
				    while no direct message can arrive. */
			}
			<dt>{memberDirectMessages}</dt>
			<dd>{dmSaid(dir)}</dd>
			<dt>{directoryRoomsYouAreIn}</dt>
			<dd>{rooms === 0 ? directoryRoomsNone : directoryRoomsCount(rooms)}</dd>
		</dl>
	);
}
