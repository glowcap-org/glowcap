// The panel at the top of the main chat, assembled from the conversation's
// current state so a direct line rewrites itself when its introduction lands.
// A log that starts mid-air reads as though something failed to load, which is
// why every kind opens by saying how far back the messages go. The main chat
// stands it before its lines as the log's `lead`. The sentences are
// `lib/text/conversation.ts`.

import { directoryName } from "../state/rooms/directory_name.ts";
import { type Conv, endedLine } from "../state/chat/conversation.ts";
import { Avatar } from "../controls/Avatar.tsx";
import { Icon } from "../controls/icons.tsx";
import { roomMarkGlyph, roomMarkTitle } from "../rooms/room_mark.tsx";
import { roomPreset } from "../state/rooms/room_policy.ts";
import { useRoomsState } from "../state/use_state.ts";
import type { RoomPlace } from "../state/rooms/rooms.ts";
import { useWriting } from "./writing.tsx";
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
import { TextLine } from "../controls/TextLine.tsx";

function introBody(conv: Conv, place: RoomPlace | null): string {
	if (conv.type === "directory") return conversationDirectory;
	if (conv.type === "room") {
		if (place === "joining") return conversationJoiningRoom;
		if (place === "away") return conversationRoomDirectoryAway;
		const beginning = conversationBeginning(conv.earlierHistory);
		if (conv.held) return beginning + conversationPrivateRoom;
		return beginning +
			(roomPreset(conv.policy) === "moderated" ? conversationModeratedRoom : conversationPublicRoom);
	}
	if (endedLine(conv) != null) return conversationClosedDirect(conv.id);
	return conv.line.state === "live" ? conversationLiveDirect : conversationPendingDirect;
}

/** The welcome card: the conversation's mark and name, and how far
 * back its messages go. */
export function ConvIntro({ conv }: { conv: Conv }) {
	const homeDirectory = useRoomsState((state) => state.homeDirectory);
	const { place } = useWriting();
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
			<TextLine className="" guidance>{introBody(conv, place)}</TextLine>
		</div>
	);
}
