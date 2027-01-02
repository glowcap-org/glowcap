// The composer's inline completion: the token under the caret and the rows
// that could finish it. The rules live in `complete.ts` as pure functions.
// This hook reads what they complete against (the members here and the
// listed rooms this tab is in) so the composer only says where the caret is.

import {
	type Candidate,
	commandArgTrigger,
	composerCandidates,
	type ListedCommand,
	roomSource,
	type Trigger,
	triggerAt,
} from "../../content/complete.ts";
import type { Conv } from "../../state/chat/conversation.ts";
import { useConversationMembers, useListedRoomsOn, useRoomsState } from "../../state/use_state.ts";
import type { ComposerState } from "./composer_state.ts";

export function useComposerCompletion(
	{ conv, draft, state, enabled, agentCommands }: {
		conv: Conv | null;
		draft: string;
		/** Where the caret is, whether the field holds it, and which token Escape
		 * put the list down for. */
		state: Pick<ComposerState, "focused" | "caret" | "dismissedAt">;
		/** Whether the field can be typed in at all. */
		enabled: boolean;
		/** The commands of the agent the field writes to in its session, or
		 * null for the conversation's own field. A room command's argument
		 * completes only in that one. */
		agentCommands: readonly ListedCommand[] | null;
	},
): { trigger: Trigger | null; candidates: readonly Candidate[] } {
	const { focused, caret, dismissedAt } = state;
	const active = focused && enabled;
	const argument = active && agentCommands == null ? commandArgTrigger(draft, caret) : null;
	const trigger = active ? argument ?? triggerAt(draft, caret) : null;

	// Keep the caret token after Escape, but stop following its sources.
	const kind = trigger?.start === dismissedAt ? null : trigger?.kind;
	const nickDir = kind === "nick" ? conv?.dir : null;
	const roomDir = kind === "room" ? conv?.dir : null;
	const peers = useRoomsState((s) => nickDir == null ? null : s.dirs.get(nickDir)?.dmablePeers);
	const you = useRoomsState((s) => nickDir == null ? "" : s.dirs.get(nickDir)?.saidNick ?? "");
	const members = useConversationMembers(kind === "nick" && conv?.type === "room" ? conv.key : null);
	const live = useRoomsState((s) => roomDir == null ? null : s.dirs.get(roomDir)?.liveRooms);
	const linkable = useListedRoomsOn(kind === "room" && trigger?.argument ? conv : null);
	if (kind == null) return { trigger, candidates: [] };
	const rooms = kind === "room" ? roomSource(trigger, draft, live ?? new Map(), linkable) : [];
	return {
		trigger,
		candidates: composerCandidates(
			trigger,
			dismissedAt,
			conv,
			draft,
			peers?.keys() ?? [],
			you,
			members,
			rooms,
			agentCommands,
		),
	};
}
