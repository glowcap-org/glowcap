// Settings changes that reload the page can lose picked files and unpersisted drafts.
import { type CommitmentSelection, useCommitments } from "../behavior/commitment.tsx";
import { reloadLosesWork } from "../state/view/build_reload.ts";
import { useRoomsStore } from "../state/use_state.ts";
import { useSession } from "../session/context.tsx";

export function useRequestReload() {
	const commitments = useCommitments();
	const store = useRoomsStore();
	const session = useSession();
	return (proceed: () => void | Promise<void>, selection?: Pick<CommitmentSelection, "except" | "act">) =>
		commitments.request(proceed, {
			...selection,
			losesOnReload: () => reloadLosesWork({ store, session: session }),
		});
}
