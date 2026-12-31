// The gear that opens Settings. Two homes, one control: the rail title while
// the list is up, and the conversation bar (left of standing) when it is away.
// Size, label, and pressed state are stated once so the two cannot drift.

import { IconButton } from "../controls/IconButton.tsx";
import { useRoomsBrowser } from "../controller/browser.ts";
import { useCommitments } from "../behavior/commitment.tsx";
import { useLayerOpen } from "../behavior/use_layer.ts";
import { settingsTitle } from "../../../lib/text/settings.ts";

export function SettingsButton(
	{ id, mobile }: { id?: string; mobile: boolean },
) {
	const browser = useRoomsBrowser();
	const commitments = useCommitments();
	const open = useLayerOpen("settings");
	return (
		<IconButton
			id={id}
			icon="gear"
			label={settingsTitle}
			size={mobile ? "large" : "normal"}
			aria-pressed={open}
			onClick={() => open ? commitments.request(() => browser.closeLayer("settings")) : browser.openSettings()}
		/>
	);
}
