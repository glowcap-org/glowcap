// Where the page keeps a failure nobody asked about, for as long as it is open,
// and where it says why Rooms did not open.
import { failureView, LocalRefusal, refusalText, renderFailure } from "../../../../lib/text/failure.ts";
import { roomsErrorIn } from "../../../../lib/error_codes.ts";
import { sessionDidNotOpen } from "../../../../lib/text/session.ts";
import { pageDidNotOpen } from "../../browser/opening_screen.ts";
import { recordWorkspaceChoice, workspaceChosen } from "../../rooms/workspace_choice.ts";
import type { PageProjection } from "../../store/projection.ts";
import * as store from "../../store.ts";

export type Report = (source: string, error: unknown) => void;

/** Keeps a failure nobody asked about in the page's diagnostics. A row there
 * is not an action that failed. A failure the reader's words explain keeps
 * them, and one nothing explains is kept as said, without advice to try
 * again. */
export function troubleReport(projection: PageProjection): Report {
	return (source, error) => {
		const view = failureView(error);
		store.noteTrouble(projection, source, view.code === "unexpected" ? view.detail : renderFailure(view));
	};
}

/** Say on the opening screen why Rooms did not open. A Rooms refusal says what
 * to do. Anything else gives a person nothing to act on, so the screen says so
 * plainly and the console keeps the cause. */
export function sayDidNotOpen(error: unknown): void {
	console.error("rooms: opening failed:", error);
	const said = error instanceof LocalRefusal || roomsErrorIn(error) != null;
	// Forgetting this tab's session choice keeps its data and shows setup. A
	// tab that has chosen none has only the page to reload.
	pageDidNotOpen(
		said ? refusalText(error) : sessionDidNotOpen,
		workspaceChosen()
			? () => {
				const refused = recordWorkspaceChoice(false);
				return refused == null ? null : refusalText(refused);
			}
			: null,
	);
}
