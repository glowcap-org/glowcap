// The message column.
//
// Layout is a pure pass in `log_blocks.ts`. This file draws what that pass
// named: the banners and the grouped rows. Nothing about who can see a banner
// is decided here, and nothing about which view the log stands in: a
// composition (the main chat, an agent's session) hands it what stands before
// the lines, what stands in their place when there are none, and what stands
// under a line.

import { memo, type ReactNode, useMemo } from "react";
import type { BridgeFacts, ChatItem, Unread } from "../state/chat/conversation.ts";
import { MessageGroup } from "./Message.tsx";
import type { LineAside, LogProps } from "../message/conversation_parts.ts";
import { useAppActs } from "../state/app_acts.ts";
import { useSessionActs } from "../session/acts.ts";
import { type Block, blocksOf, type SysLine } from "../content/log_blocks.ts";
import { draftKey } from "../state/all.ts";
import { conversationLoadingEarlier, logNewMessages } from "../../../lib/text/conversation.ts";
import { messagesLabel } from "../../../lib/text/controls.ts";

/** The line the "New messages" rule hangs above, or null when there is none. */
function rulePlace(unread: Unread): number | null {
	return unread.kind === "caught-up" ? null : unread.from;
}

function sysLine(line: SysLine) {
	if (line.presence == null) return <span key={line.key} className="sys-line">{line.text}</span>;
	const live = line.presence.replayed ? "off" : undefined;
	const details = line.presence.details;
	return (
		<div key={line.key} className="sys-line" aria-live={live} aria-atomic={details == null ? true : undefined}>
			{details == null ? line.text : (
				<details>
					<summary aria-atomic="true">{line.text}</summary>
					<div aria-live="off">{details}</div>
				</details>
			)}
		</div>
	);
}

function drawBlock(
	block: Block,
	nick: string,
	convKey: string,
	onRetry: (id: number) => void,
	onEdit: ((item: ChatItem) => void) | undefined,
	onWithdraw: (id: number) => void,
	onMention: ((who: string) => void) | undefined,
	changing: number | undefined,
	/** What the bridge behind this room calls its own, so an author line can name
	 * a foreign member the way the roster does. Undefined in an ordinary room. */
	bridge: BridgeFacts | undefined,
	aside: LineAside | undefined,
): ReactNode {
	switch (block.kind) {
		case "day":
			return (
				<div key={block.key} className="divider">
					<span>{block.label}</span>
				</div>
			);
		case "unread":
			return (
				<div key={block.key} className="divider unread">
					<span>{logNewMessages}</span>
				</div>
			);
		case "banner":
			return (
				<div key={block.key} className={block.className}>
					<span className="sys-line">{block.text}</span>
				</div>
			);
		case "span":
			return block.who !== undefined
				? (
					<div
						key={block.key}
						className="sys here"
						role="group"
						aria-label={block.who}
					>
						<div className="sys-aside">
							<span className="aside-mark" aria-hidden="true">{block.who}</span>
							<div className="sys-run">
								{block.lines.map(sysLine)}
							</div>
						</div>
					</div>
				)
				: (
					<div key={block.key} className={block.className}>
						<div className="sys-run">
							{block.lines.map(sysLine)}
						</div>
					</div>
				);
		case "group":
			return (
				<MessageGroup
					key={block.key}
					group={block.group}
					nick={nick}
					convKey={convKey}
					onRetry={onRetry}
					onEdit={onEdit}
					onWithdraw={onWithdraw}
					onMention={onMention}
					bridge={bridge}
					changing={changing}
					aside={aside}
				/>
			);
	}
}

function LogPane(
	{
		conv,
		history,
		unread,
		nick,
		hidden,
		ignored,
		changing,
		readingEarlier,
		place,
		thread,
		draftActions = true,
		id,
		className,
		lead,
		empty,
		aside,
		ref,
	}: LogProps,
) {
	// The history array is replaced only when a line arrives or changes, so this
	// pass runs then and not on every unrelated repaint (a typing flag, a member
	// coming online). The rows below memoise on their own group, so an arriving
	// line repaints the newest row alone.
	const blocks = useMemo(
		() => (conv ? blocksOf(history, rulePlace(unread), ignored, place) : []),
		[conv, history, unread, ignored, place],
	);
	// Bound once per conversation, so the rows below keep comparing equal while
	// you type. The verb table never changes, so this only moves when the
	// conversation does.
	//
	// The key is taken out of the conversation before the verbs close over it,
	// because the key is the whole of what they use. `conv` itself is a fresh
	// object on every arriving line, so a verb that captured it would either
	// rebind on every line, redrawing the rows these are memoised for, or
	// hold a stale object and depend on a comment to say why that is harmless.
	// Closing over the string is the same behavior with none of that to argue.
	const app = useAppActs();
	const acts = useSessionActs();
	const convKey = conv?.key;
	const retry = useMemo(
		() => (id: number) => convKey != null && acts.retry(convKey, id),
		[convKey, acts],
	);
	// Changing a line puts its words back in the composer, which is where text
	// is written, and names the line they came from. The name is the part that
	// matters: `/edit` changes the most recent line, and a pencil pressed on an
	// older one has to change that one.
	const edit = useMemo(
		() => {
			if (!draftActions || convKey == null) return undefined;
			const target = draftKey(convKey, thread);
			return (item: ChatItem) =>
				item.attachments !== undefined && item.attachments.length > 0
					? app.changeFiles(item.id, item.text, item.attachments, target)
					: app.changeLine(item.id, item.text, target);
		},
		[app, convKey, draftActions, thread],
	);
	const mention = useMemo(
		() => !draftActions || convKey == null ? undefined : (who: string) => acts.mention(who, thread, convKey),
		[convKey, draftActions, acts, thread],
	);
	const withdraw = useMemo(
		() => (id: number) => convKey != null && acts.withdraw(convKey, id),
		[convKey, acts],
	);
	return (
		<section
			id={id}
			className={className}
			ref={ref}
			// The way back to the latest hands the keyboard here once it hides.
			tabIndex={-1}
			aria-live="polite"
			aria-label={messagesLabel}
			hidden={hidden}
		>
			{conv && (
				<>
					{lead}
					{readingEarlier && (
						<div
							className="history-loading"
							data-arrival="fade"
							role="status"
							aria-label={conversationLoadingEarlier}
						>
							<span className="history-loading-line shimmer" />
							<span className="history-loading-line short shimmer" />
						</div>
					)}
					{blocks.map((block) =>
						drawBlock(
							block,
							nick,
							conv.key,
							retry,
							edit,
							withdraw,
							mention,
							changing,
							conv.type === "room" ? conv.bridge : undefined,
							aside,
						)
					)}
					{blocks.length === 0 && empty}
				</>
			)}
		</section>
	);
}

// Memoised for the same reason the panes in Layout are: the draft is a store field,
// so a keystroke replaces the state object, and none of the props above change
// with it. Without this the log re-renders per character and React re-runs the
// row comparator once for every message in the conversation.
export const Log = memo(LogPane);
