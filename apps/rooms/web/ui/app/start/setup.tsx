// Asks which session to open, when this tab has none to go back to.
import { ModalProvider } from "../../behavior/modal.ts";
import { markAssembled, standAtFrontOfPrivilegedAddress } from "../../browser/opening_screen.ts";
import { pinnedWorkspace } from "../../session/workspace/workspace_choice.ts";
import type { Screen } from "./screen.tsx";
import type { SessionStart } from "./session.ts";

/** What setup has to say when it opens. */
export interface SetupReason {
	/** The shared session a link offered. */
	capability?: string;
	/** Why the last act did not finish. */
	error?: string;
	/** Why the saved session `pin` did not open. */
	recoveryError?: string;
	/** Whether another tab has that session open. */
	contended?: boolean;
	/** The saved session this tab goes back to. */
	pin?: string | null;
}

export async function showSetup(
	screen: Screen,
	sessions: SessionStart,
	{ capability = "", error = "", recoveryError = "", contended = false, pin = pinnedWorkspace() }: SetupReason,
): Promise<void> {
	standAtFrontOfPrivilegedAddress();
	const [{ SessionSetup }, { SetupWorkspaceRows }] = await Promise.all([
		import("../../setup/SessionSetup.tsx"),
		import("../../setup/SavedWorkspaces.tsx"),
		markAssembled(),
	]);
	sessions.recover(pin);
	screen.ask(
		<ModalProvider key="session-setup">
			<SessionSetup
				initialCapability={capability}
				initialError={error}
				initialPinUnavailable={contended}
				renderSavedWorkspaces={(controls) => (
					<SetupWorkspaceRows
						pin={pin}
						recoveryError={recoveryError}
						contended={contended}
						heldHere={sessions.openedId}
						onDeleted={sessions.forget}
						controls={controls}
					/>
				)}
			/>
		</ModalProvider>,
	);
}
