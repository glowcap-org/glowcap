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
import type { DirView } from "../../state/rooms/directory.ts";
import { useConversationMembers, useListedRoomsOn } from "../../state/use_state.ts";
import type { ComposerState } from "./composer_state.ts";

export function useComposerCompletion(
	{ conv, draft, state, enabled, dir, agentCommands }: {
		conv: Conv | null;
		draft: string;
		/** Where the caret is, whether the field holds it, and which token Escape
		 * put the list down for. */
		state: Pick<ComposerState, "focused" | "caret" | "dismissedAt">;
		/** Whether the field can be typed in at all. */
		enabled: boolean;
		/** The conversation's directory: who the reader is there, its rooms, and
		 * the people a direct message can reach, whom a command that brings
		 * somebody in (`/invite`, `/msg`) completes against. */
		dir: DirView | null;
		/** The commands of the agent the field writes to in its session, or
		 * null for the conversation's own field. A room command's argument
		 * completes only in that one. */
		agentCommands: readonly ListedCommand[] | null;
	},
): { trigger: Trigger | null; candidates: readonly Candidate[] } {
	const members = useConversationMembers(conv?.type === "room" ? conv.key : null);
	const linkable = useListedRoomsOn(conv);
	const { focused, caret, dismissedAt } = state;
	const argument = agentCommands == null ? commandArgTrigger(draft, caret) : null;
	const trigger = focused && enabled ? argument ?? triggerAt(draft, caret) : null;
	const rooms = roomSource(trigger, draft, dir?.liveRooms ?? new Map(), linkable);
	return {
		trigger,
		candidates: composerCandidates(
			trigger,
			dismissedAt,
			conv,
			draft,
			dir?.dmablePeers.keys() ?? [],
			dir?.saidNick ?? "",
			members,
			rooms,
			agentCommands,
		),
	};
}
