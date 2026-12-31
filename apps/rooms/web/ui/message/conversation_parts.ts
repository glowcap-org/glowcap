// The log and the composer of a conversation, as the views that draw them know
// them. The conversation column draws its own. An agent's session opens in a
// dialog over the column, loads apart from it, and takes the same two parts
// from here, so the page loads them once.
import { type ComponentType, createContext, type ReactNode, type Ref } from "react";
import type { ListedCommand } from "../content/complete.ts";
import type { LogPlace } from "../content/log_blocks.ts";
import type { ChatItem, Conv, Item, Unread } from "../state/chat/conversation.ts";

/** What a composition stands under one of its lines, or null under one it
 * marks nothing about. The log draws it after the line's bubble, in the
 * line's group. */
export type LineAside = (item: ChatItem) => ReactNode;

export interface LogProps {
	conv: Conv | null;
	/** This conversation's log. Passed rather than read here so the log stays
	 * a function of its props, and so an arriving line repaints without the
	 * conversation identity changing. */
	history: readonly Item[];
	/** Where the "New messages" rule hangs, from the unread map rather than
	 * the conversation. */
	unread: Unread;
	nick: string;
	/** Whether a read of earlier history has run long enough to say so. */
	readingEarlier: boolean;
	hidden: boolean;
	/** The line this window is part way through rewriting, so the log can say
	 * which one it is. Passed rather than read here for the same reason the
	 * ignored set is: the log stays a function of its props. */
	changing: number | undefined;
	/** Names this window is not showing. Passed rather than read here so the
	 * log keeps being a function of its props, and so unignoring somebody
	 * repaints for the same reason an arriving line does. */
	ignored: ReadonlySet<string>;
	/** The lines the log shows, every line of the main stream when absent. */
	place?: LogPlace;
	thread?: string;
	draftActions?: boolean;
	id?: string;
	className?: string;
	/** What stands before the lines, such as the main chat's welcome card. */
	lead?: ReactNode;
	/** What stands in the lines' place while the place shows none. */
	empty?: ReactNode;
	/** What stands under a line, such as where a session's ask was said. */
	aside?: LineAside;
	ref?: Ref<HTMLElement>;
}

export interface ComposerProps {
	conv: Conv | null;
	/** The room thread this composer posts into, or the main stream when
	 * absent. Typing and saved mentions are the main stream's, so a thread's
	 * composer carries neither. */
	thread?: string;
	/** Whom the field says it reaches, when that is not the conversation. */
	to?: string;
	/** The commands of the agent whose session this field writes to, or null
	 * for the conversation's own field. A line to an agent goes as written,
	 * and a slash lists the agent's commands in place of the room's. */
	agentCommands?: readonly ListedCommand[] | null;
	/** The suffix every element id here takes, so two composers on one page
	 * never share one. */
	scope?: string;
	/** What stands in the row by the send. It is drawn there from outside the
	 * form, so a press in it never reaches the form. */
	beside?: ReactNode;
}

export interface ConversationParts {
	readonly Log: ComponentType<LogProps>;
	readonly Composer: ComponentType<ComposerProps>;
}

/** Null outside a conversation column. */
export const ConversationPartsContext = createContext<ConversationParts | null>(null);
