import { useSyncExternalStore } from "react";
import { useManagedSession } from "../session/managed/context.tsx";
import type { DraftFailure } from "../session/managed/lines/drafts.ts";
import { useRoomsSession } from "../controller/session.ts";
import { useSessionPermission } from "../hooks.ts";
import { Button } from "../controls/Button.tsx";
import { Said } from "../controls/Said.tsx";
import { useAsyncAction } from "../behavior/async_action.ts";
import {
	composerDraftConflict,
	composerDraftConflictFiles,
	composerRetrySync,
	composerUnsynced,
	composerUseSessionDraft,
} from "../../../lib/text/controls.ts";

export function useDraftFailure(id: string | null): DraftFailure | undefined {
	const session = useManagedSession();
	const failure = () => id == null ? undefined : session.drafts.failure(id);
	return useSyncExternalStore(session.subscribe, failure, failure);
}

/** The notice for a draft the session could not keep. `id` is the key the
 * session keeps the draft under, and `draft` the page's key of it. */
export function DraftSync({ id, draft, failure, files }: {
	id: string | null;
	draft: string | null;
	failure: DraftFailure | undefined;
	files: boolean;
}) {
	const session = useManagedSession();
	const canRetry = useSessionPermission("interactWorkspace");
	const composer = useRoomsSession();
	const retry = useAsyncAction(async () => {
		if (id != null) await session.drafts.flush(id);
	});
	if (failure == null) return null;
	if (failure.conflict && draft != null) {
		return (
			<div className="draft-sync">
				<Said kind="warning">{composerDraftConflict}{files ? ` ${composerDraftConflictFiles}` : ""}</Said>
				<Button variant="link" onClick={() => composer.useSessionDraft(draft)}>
					{composerUseSessionDraft}
				</Button>
			</div>
		);
	}
	return (
		<div className="draft-sync">
			<Said kind="warning">{`${composerUnsynced} ${failure.text}`}</Said>
			<Button variant="link" busy={retry.busy} disabled={!canRetry} onClick={() => void retry.run()}>
				{composerRetrySync}
			</Button>
		</div>
	);
}
