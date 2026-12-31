import { roomAudienceText as words } from "../../../lib/text/conversation.ts";
import { savedMentionsRefused } from "../../../lib/text/controls.ts";
import { useLateRefusal } from "../behavior/late_refusal.ts";
import { useAsyncAction } from "../behavior/async_action.ts";
import type { RoomConv } from "../rooms/conversation.ts";
import { useRoomsSession } from "../controller/session.ts";
import { ComposerContext } from "./ComposerContext.tsx";

export function SavedMentions({ room, focusDraft }: { room: RoomConv; focusDraft: () => void }) {
	const session = useRoomsSession();
	const stop = useAsyncAction(async () => {
		await session.setRoomAudience(room.key, []);
	}, useLateRefusal((why) => savedMentionsRefused(room.id, why)));
	const names = room.audience;
	if (!names?.length) return null;
	const mentions = names.map((name) => "@" + name).join(", ");
	return (
		<>
			<ComposerContext
				id="savedMentions"
				dismissLabel={words.stop}
				dismiss={() => {
					focusDraft();
					void stop.run();
				}}
				busy={stop.busy}
			>
				{words.keeping} <bdi title={mentions}>{mentions}</bdi>
			</ComposerContext>
			{stop.why && <span role="alert">{stop.why}</span>}
		</>
	);
}
