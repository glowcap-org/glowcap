// The panel at the top of the main chat, assembled from the conversation's
// current state so a direct line rewrites itself when its introduction lands.
// A log that starts mid-air reads as though something failed to load, which is
// why every kind opens by saying how far back the messages go. The main chat
// stands it before its lines as the log's `lead`. The sentences are
// `lib/text/conversation.ts`.

import type { Conv } from "../conversation.ts";
import { Avatar } from "../Avatar.tsx";
import { Icon } from "../icons.tsx";
import { roomMarkGlyph, roomMarkTitle } from "../room_mark.tsx";
import { roomPreset } from "../room_policy.ts";
import { directoryName } from "../text.ts";
import { useRoomsState } from "../hooks.ts";
import { roomJoiningNow } from "../store/rooms.ts";
import type { DirId, DirView } from "../directory.ts";
import {
	conversationBeginning,
	conversationClosedDirect,
	conversationDirectory,
	conversationJoiningRoom,
	conversationLiveDirect,
	conversationModeratedRoom,
	conversationPendingDirect,
	conversationPrivateRoom,
	conversationPublicRoom,
	conversationRoomDirectoryAway,
} from "../../../lib/text/conversation.ts";
import { DirectReconnect } from "./DirectReconnectPlaces.tsx";
import { TextLine } from "../TextLine.tsx";

function introBody(conv: Conv, dirs: ReadonlyMap<DirId, DirView>): string {
	if (conv.type === "directory") return conversationDirectory;
	if (conv.type === "room") {
		if (conv.membership.state === "joining") {
			return roomJoiningNow(conv, dirs) ? conversationJoiningRoom : conversationRoomDirectoryAway;
		}
		const beginning = conversationBeginning(conv.earlierHistory);
		if (conv.held) return beginning + conversationPrivateRoom;
		return beginning +
			(roomPreset(conv.policy) === "moderated" ? conversationModeratedRoom : conversationPublicRoom);
	}
	if (conv.line === "closed") return conversationClosedDirect(conv.id);
	return conv.line === "live" ? conversationLiveDirect : conversationPendingDirect;
}

/** The welcome card: the conversation's mark and name, how far back its
 * messages go, and the way to reconnect a direct line. */
export function ConvIntro({ conv }: { conv: Conv }) {
	const homeDirectory = useRoomsState((state) => state.homeDirectory);
	const dirs = useRoomsState((state) => state.dirs);
	const body = introBody(conv, dirs);
	const pending = (conv.type === "room" && conv.membership.state === "joining") ||
		(conv.type === "dm" && conv.line !== "live");
	return (
		<div className="conv-intro" data-motion="reflow">
			{
				/* The same mark the title and the rail wear: a public room is its
			   hash-name, a private one a lock, a person their chip. */
			}
			<h2>
				{conv.type === "room" && (
					<span
						className={conv.held ? "hash held-lock" : "hash"}
						aria-hidden="true"
						title={roomMarkTitle(roomPreset(conv.policy))}
					>
						{roomMarkGlyph(roomPreset(conv.policy), 15)}
					</span>
				)}
				{conv.type === "directory" && (
					<span className="hash" aria-hidden="true">
						<Icon name="directory" size={15} />
					</span>
				)}
				{conv.type === "dm" && <Avatar name={conv.id} />}
				{conv.type === "directory" ? directoryName(conv.dir, homeDirectory) : conv.id}
			</h2>
			<TextLine className="" guidance={!pending}>{body}</TextLine>
			{conv.type === "dm" && <DirectReconnect key={conv.key} conv={conv} />}
		</div>
	);
}
