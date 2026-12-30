// What the conversation column hands the views drawn from it: the log and the
// composer that draw the conversation, and the agent sessions its composer has
// read. An agent's session opens in a dialog over the column. The dialog loads
// apart from the column and takes the two parts from here, so it is drawn by
// the column's own log and composer, and the page loads them once.
import { createContext } from "react";
import type { Composer } from "./Composer.tsx";
import type { Log } from "./Log.tsx";
import type { StandingSession } from "../live/SessionRow.tsx";

/** The published agent sessions already read for this column's composer. */
export interface ConversationPublications {
	readonly conversation: string;
	readonly rows: readonly StandingSession[];
}

export interface ConversationColumn {
	readonly Log: typeof Log;
	readonly Composer: typeof Composer;
	readonly publications: ConversationPublications | null;
	readonly publishSessions: (value: ConversationPublications | null) => void;
}

export const ConversationColumnContext = createContext<ConversationColumn | null>(null);
