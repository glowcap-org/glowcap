// An agent's session in its dialog, drawn as the conversation draws itself:
// the conversation's lines at the session's place, by the log, and the
// conversation's composer, whose lines post there. In a room the place is the
// bot's thread, with the lines that asked its turns wherever they were said,
// and a direct conversation, which is itself the thread, shows every line. A
// turn stands at its agent line with its card, as in the main chat, and an
// act stands as one quiet line.
//
// What the session says that the main chat does not is here: where each turn
// was asked (`origin.tsx`), what its lines say before anything asked it, and
// where to ask again once it ended.
import { type DragEvent, useContext, useLayoutEffect, useMemo, useRef, useState } from "react";
import type { Thread } from "../../../../lib/live/thread.ts";
import { logSettingToggled } from "../../../../lib/text/log.ts";
import { listedCommands } from "./commands.ts";
import { slashListsCommands } from "../../complete.ts";
import {
	liveComposeEnded,
	liveMessageAgent,
	liveThreadAskHere,
	liveThreadConversationUnavailable,
	liveThreadNoTurns,
	liveThreadReset,
	liveThreadTurns,
} from "../../../../lib/text/live_opened.ts";
import { CAUGHT_UP, type Item, NO_HISTORY } from "../../conversation.ts";
import { draftKey } from "../../store.ts";
import { useRoomsBrowser } from "../../controller/browser.ts";
import { useRoomsState } from "../../hooks.ts";
import { roomCalled } from "../../text.ts";
import type { LogPlace } from "../../log_blocks.ts";
import { ConversationSettingsContext } from "../../panes/conversation_settings.ts";
import { LogRowContext, RowChange } from "../../panes/log_row.ts";
import type { LiveDrawn } from "../kind.ts";
import { ThreadStatus } from "./ThreadParts.tsx";
import { useLivePlace } from "../place.ts";
import { LinkedTurns } from "./LinkedTurns.tsx";
import { missingTurns, named, originAside, refKeys } from "./origin.tsx";

/** The lines `thread` shows in a room by its word, or in a direct
 * conversation every line, and the names its settings go by. The
 * conversation's own notices (who joined, what this device keeps) stay in
 * the main chat. */
function threadPlace(thread: Thread, direct: boolean): LogPlace {
	const said = new Set(
		thread.turns.flatMap((turn) => [...turn.asks, ...(turn.line == null ? [] : [turn.line])]).flatMap(refKeys),
	);
	return {
		shows: (item) => {
			if (item.kind !== "chat") return false;
			if (direct) return true;
			if (
				thread.word != null && item.place != null && "word" in item.place && item.place.word === thread.word
			) {
				return true;
			}
			return named(said, item);
		},
		setting: (id, value) => {
			const setting = thread.settings.find((held) => held.id === id);
			if (setting == null) return null;
			if (typeof value === "boolean") return { name: setting.name, value: logSettingToggled(value) };
			const named = "choice" in setting.value
				? setting.value.choice.choices.find((choice) => choice.value === value)?.name
				: undefined;
			return { name: setting.name, value: named ?? value };
		},
	};
}

/** `lines` as last drawn while they hold the same items, so a line said
 * elsewhere in the room is no change to this view. */
function useSameLines(lines: readonly Item[]): readonly Item[] {
	const [held, setHeld] = useState(lines);
	if (held === lines || held.length === lines.length && held.every((line, index) => line === lines[index])) {
		return held;
	}
	setHeld(lines);
	return lines;
}

/** The conversation the view stands in and its history. */
function useThreadOf() {
	const place = useLivePlace();
	const settings = useContext(ConversationSettingsContext);
	const key = place?.conv ?? "";
	const conv = useRoomsState((state) => state.convs.get(key) ?? null);
	const history = useRoomsState((state) => state.histories.get(key) ?? NO_HISTORY);
	const room = conv?.type === "room" ? roomCalled(conv.id, conv.held) : null;
	return { conv, history, settings, room };
}

/** The session's lines, as the conversation's log draws them, each that
 * began a turn marked with where it was asked. Before anything asked, the
 * lines say so, and say who reads an ask made here. */
export function ThreadLines({ value, under }: LiveDrawn<Thread>) {
	const { conv, history, settings, room } = useThreadOf();
	const direct = conv?.type === "dm";
	const shown = useMemo(() => threadPlace(value, direct), [value, direct]);
	const aside = useMemo(() => originAside(value, room), [value, room]);
	const place = useLivePlace();
	const hasLog = conv != null && settings != null;
	const ignored = settings?.ignored;
	const poster = place?.poster;
	const visible = useMemo(() => {
		if (!hasLog) return value.turns;
		return missingTurns(value, history)
			.filter(({ line }) => !ignored?.has((line?.from ?? poster ?? "").toLowerCase()));
	}, [hasLog, value, history, ignored, poster]);
	const retained = under != null && visible.length > 0 && (
		<LinkedTurns
			heading={liveThreadTurns}
			turns={visible.map((turn) => ({ ...turn.transcript, place: turn }))}
			publicWatch={value.control == null}
			under={under}
		/>
	);
	const composing = useComposing(value);
	const asking = composing != null;
	const thread = composing?.thread;
	const changing = useRoomsState((state) =>
		composing == null ? undefined : state.drafts.get(draftKey(composing.conv.key, thread))?.changing
	);
	// The lines are read from the store here, so the view that scrolls them is
	// told of each that lands.
	const { landed } = useContext(LogRowContext);
	const lines = useSameLines(useMemo(() => history.filter(shown.shows), [history, shown]));
	const newest = lines.at(-1);
	const last = useRef(newest?.id);
	useLayoutEffect(() => {
		if (last.current === newest?.id) return;
		last.current = newest?.id;
		landed(newest?.kind === "chat" && newest.mine);
	}, [newest, landed]);
	if (conv == null || settings == null) {
		return (
			<>
				<p className="live-session-empty">{liveThreadConversationUnavailable}</p>
				{retained}
			</>
		);
	}
	const { Log } = settings;
	const empty = value.turns.length > 0 ? null : (
		<p className="live-session-empty guidance">
			{asking ? `${liveThreadNoTurns} ${liveThreadAskHere(room)}` : liveThreadNoTurns}
		</p>
	);
	return (
		<>
			<RowChange of={lines} />
			<Log
				conv={conv}
				history={history}
				unread={CAUGHT_UP}
				nick={settings.nick}
				readingEarlier={false}
				hidden={false}
				changing={changing}
				ignored={settings.ignored}
				place={shown}
				thread={thread}
				draftActions={asking}
				className="thread-log"
				aside={aside}
				lead={retained}
				empty={empty}
			/>
		</>
	);
}

/** Where the view's composer posts, or null when it draws none: the session
 * ended, or the view stands under no conversation's line, or the bot has not
 * opened its thread in the room yet. */
function useComposing(value: Thread) {
	const { conv, settings } = useThreadOf();
	if (conv == null || settings == null || value.status !== "open" || conv.type === "directory") return null;
	if (conv.type === "room" && value.word == null) return null;
	return { conv, settings, thread: conv.type === "room" ? value.word ?? undefined : undefined };
}

/** Whether a drag carries files, as the conversation's column asks. */
function carriesFiles(event: DragEvent): boolean {
	return event.dataTransfer.types.includes("Files");
}

/** The conversation's composer, posting into the session's thread in a room
 * and into the conversation in a direct one, with how the session stands by
 * its send. Files dropped on it attach here and not to the conversation's own
 * draft under the dialog. */
export function ThreadCompose(drawn: LiveDrawn<Thread>) {
	const composing = useComposing(drawn.value);
	const commands = useMemo(() => listedCommands(drawn.value.commands), [drawn.value.commands]);
	const offersCommands = slashListsCommands(commands);
	const browser = useRoomsBrowser();
	const place = useLivePlace();
	if (composing == null) return null;
	const { conv, settings, thread } = composing;
	const { Composer } = settings;
	return (
		<div
			className="live-compose"
			onDragEnter={(event) => event.stopPropagation()}
			onDragOver={(event) => {
				event.stopPropagation();
				if (carriesFiles(event)) event.preventDefault();
			}}
			onDrop={(event) => {
				event.stopPropagation();
				if (!carriesFiles(event)) return;
				event.preventDefault();
				browser.addFiles([...event.dataTransfer.files], thread);
			}}
		>
			<Composer
				thread={thread}
				to={thread == null && !offersCommands
					? undefined
					: liveMessageAgent(place?.poster ?? "", offersCommands)}
				agentCommands={commands}
				scope="-session"
				beside={<ThreadStatus {...drawn} />}
				canInteract={settings.canInteract}
				conv={conv}
				nick={settings.nick}
				liveRooms={settings.liveRooms}
				reachable={settings.reachable}
				mobile={settings.mobile}
				enabled={settings.composerEnabled}
				phase={settings.composerPhase}
				availability={settings.composerAvailability}
			/>
		</div>
	);
}

/** The view's foot, where no composer stands to hold how the session
 * stands, and once the session ended or lost contact, where to ask its
 * agent again. */
export function ThreadFoot(drawn: LiveDrawn<Thread>) {
	const composing = useComposing(drawn.value);
	const { room } = useThreadOf();
	const place = useLivePlace();
	if (composing != null) return null;
	const recovery = drawn.value.status === "reset"
		? liveThreadReset(room != null)
		: drawn.value.status !== "open" && place != null
		? liveComposeEnded(place.poster, room)
		: null;
	return (
		<>
			{recovery != null && <p className="live-compose-ended">{recovery}</p>}
			<ThreadStatus {...drawn} />
		</>
	);
}
