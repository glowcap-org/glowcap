import { railToggleLabel } from "../../../lib/text/controls.ts";
import { railHide, railShow } from "../../../lib/text/conversation.ts";
import { IconButton } from "../controls/IconButton.tsx";
import { useRoomsState } from "../state/use_state.ts";
import { unreadTotal } from "../state/store.ts";

/** One control stays in place while the rail and conversation move around it. */
export function RailToggle({ shown, mobile, onToggle }: { shown: boolean; mobile: boolean; onToggle: () => void }) {
	const unread = useRoomsState(unreadTotal);
	return (
		<IconButton
			id="roomsRailToggle"
			className={!shown && unread > 0 ? "mark-btn has-unread" : "mark-btn"}
			icon="mark-line"
			label={railToggleLabel}
			size={mobile ? "large" : "normal"}
			title={shown ? railHide : railShow}
			aria-expanded={shown}
			aria-controls="roomsRail"
			onClick={onToggle}
		/>
	);
}
