// What the conversation on screen gives the views drawn from it: who the
// reader is there, what they may do, how the page is laid out, and the log and
// composer that draw it. The page column provides it, and a dialog over the
// column reads it, so an agent's thread drawn in a dialog is the column's own
// log and composer. The dialog loads apart from the column and takes the two
// from here, so the page loads them once, with the column.
import { createContext } from "react";
import type { Composer } from "./Composer.tsx";
import type { Log } from "./Log.tsx";
import type { LiveRooms, SessionPhase } from "../directory.ts";
import type { SendControlPolicy } from "../send_controls.ts";
import type { StandingSession } from "../live/SessionRow.tsx";

/** The published agent sessions already read for this column's composer. */
export interface ConversationPublications {
	readonly conversation: string;
	readonly rows: readonly StandingSession[];
}

export interface ConversationSettings {
	readonly canInteract: boolean;
	readonly nick: string;
	readonly liveRooms: LiveRooms;
	readonly reachable: ReadonlySet<string>;
	readonly composerEnabled: boolean;
	readonly composerPhase: SessionPhase;
	readonly composerAvailability: string;
	readonly ignored: ReadonlySet<string>;
	readonly sendControls: SendControlPolicy;
	readonly mobile: boolean;
	readonly Log: typeof Log;
	readonly Composer: typeof Composer;
	readonly publications?: ConversationPublications | null;
	readonly publishSessions?: (value: ConversationPublications | null) => void;
}

export const ConversationSettingsContext = createContext<ConversationSettings | null>(null);
