// Settings changes that reload the page can lose picked files and unpersisted drafts.
import { type CommitmentSelection, useCommitments } from "../behavior/commitment.tsx";
import { reloadLosesWork } from "../store/build_reload.ts";
import { useRoomsProjection } from "../hooks.ts";
import { useManagedSession } from "../session/managed/context.tsx";

export function useRequestReload() {
	const commitments = useCommitments();
	const projection = useRoomsProjection();
	const session = useManagedSession();
	return (proceed: () => void | Promise<void>, selection?: Pick<CommitmentSelection, "except" | "act">) =>
		commitments.request(proceed, {
			...selection,
			losesOnReload: () => reloadLosesWork({ projection, managedSession: session }),
		});
}
