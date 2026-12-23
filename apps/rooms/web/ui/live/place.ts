// Where the line that links an object stands: who posted it, the
// conversation it is in, as its header names it, and who reads it there. A view drawn from that line
// stands inside the place, so a kind a reader names by where it stands,
// rather than by what it holds, reads it there.
import { createContext, useContext, useEffect, useMemo, useState, useSyncExternalStore } from "react";
import { TRANSCRIPT_KIND } from "../../../lib/application_data.ts";
import { sameName } from "../../../lib/limits.ts";
import { isRoomAuthor } from "../../../lib/room/author.ts";
import type { LineRef } from "../../../lib/live/line_ref.ts";
import type { TurnPlace } from "../../../lib/live/thread.ts";
import { LocalRefusal } from "../../../lib/text/failure.ts";
import { type ChatItem, type Conv, type Item, type RoomConv, silencedByIgnore } from "../conversation.ts";
import { useRoomsState } from "../hooks.ts";
import type { State } from "../store/projection.ts";
import { useManagedSessionOrNull } from "../session/managed/context.tsx";
import { coordinate } from "../session/managed/model.ts";
import { roomCalled } from "../text.ts";

export interface LivePlace {
	/** The nick of the member who posted the line. */
	readonly poster: string;
	/** The room the line is in, as its header names it, or null in a direct
	 * message, which is named by the member it is with. */
	readonly room: string | null;
	/** The nick this reader goes by in that conversation, or "" before they
	 * have one. */
	readonly reader: string;
	readonly seatAuthor?: string;
	/** The key of the conversation the line is in, where the view draws the
	 * conversation's own lines and posts into it. */
	readonly conv?: string;
	/** The link the line carries, which every member reads. An act names it,
	 * never the link this page follows the object through. */
	readonly line?: string;
	/** The exact room thread named by the line carrying the public link. */
	readonly lineThread?: string;
	/** The publication reached from the conversation: its room word, or null
	 * for the standing session on an exact direct route. */
	readonly thread?: string | null;
}

/** The place of a line `poster` posted in `conv`, read by `reader`. */
export function livePlace(poster: string, conv: Conv | undefined, reader = ""): LivePlace {
	return { poster, room: conv?.type === "room" ? roomCalled(conv.id, conv.held) : null, reader };
}

/** The nick this reader goes by in the conversation at `convKey`, or "". */
export function readerIn(state: Readonly<State>, convKey: string): string {
	const conv = state.convs.get(convKey);
	return conv == null ? "" : state.dirs.get(conv.dir)?.nick ?? "";
}

/** The place of the line `poster` posted in the conversation `convKey`
 * carrying the link `line`, read by the reader there. The place keeps the
 * link the line carries, whatever link this page follows its object through. */
export function useLinePlace(poster: string, convKey: string, line: string, lineThread?: string): LivePlace {
	const room = useRoomsState((state) => livePlace(poster, state.convs.get(convKey)).room);
	const reader = useRoomsState((state) => readerIn(state, convKey));
	const seatAuthor = useSeatAuthor(convKey);
	return useMemo(() => ({ poster, room, reader, seatAuthor, conv: convKey, line, lineThread }), [
		poster,
		room,
		reader,
		seatAuthor,
		convKey,
		line,
		lineThread,
	]);
}

type Seat = NonNullable<RoomConv["seat"]>;

// A room with live objects reads its seat once. The cache follows the
// projection seat's lifetime, even when a room's topic or roster changes.
interface AuthorRead {
	readonly generation: number;
	readonly result: Promise<unknown>;
	author?: string;
}
const authors = new WeakMap<Seat, AuthorRead>();
const noSeatSubscription = () => () => {};

function useSeatAuthor(convKey: string): string | undefined {
	const session = useManagedSessionOrNull();
	const seat = useRoomsState((state) => {
		const conv = state.convs.get(convKey);
		return conv?.type === "room" ? conv.seat : undefined;
	});
	const [read, setRead] = useState<{ seat: Seat; author: string }>();
	const author = read?.seat === seat ? read?.author : undefined;
	const generationOf = () => session?.link?.generation ?? 0;
	const generation = useSyncExternalStore(
		seat != null && author == null ? session?.subscribe ?? noSeatSubscription : noSeatSubscription,
		generationOf,
		generationOf,
	);
	useEffect(() => {
		if (session == null || seat == null || author != null) return;
		let current = true;
		let asked = authors.get(seat);
		if (asked == null || (asked.author == null && asked.generation !== generation)) {
			const result = session.reads.runWhenReady({ seat, generation }, () => {
				if (generationOf() !== generation) return Promise.reject(new LocalRefusal("session-unread"));
				return session.request((workspace) => workspace.roomAuthor(coordinate("roomSeat", seat.key)));
			});
			asked = { generation, result };
			authors.set(seat, asked);
		}
		const request = asked;
		const clear = () => {
			if (authors.get(seat) === request) authors.delete(seat);
		};
		void request.result.then((value) => {
			if (!isRoomAuthor(value)) return clear();
			request.author = value;
			if (current) setRead({ seat, author: value });
		}, clear);
		return () => {
			current = false;
		};
	}, [session, seat, generation, author]);
	return author;
}

const Place = createContext<LivePlace | null>(null);

export const LivePlaceProvider = Place.Provider;

/** Where the line this view stands under was posted, or null outside one. */
export function useLivePlace(): LivePlace | null {
	return useContext(Place);
}

/** The line `ref` names in a conversation's history, whoever it says said it. */
function lineNamed(history: readonly Item[], ref: LineRef, room: boolean): ChatItem | undefined {
	return history.findLast((item): item is ChatItem =>
		item.kind === "chat" &&
		(room ? item.lineId === ref.id : item.number === ref.id && sameName(item.from, ref.from))
	);
}

/** The line `ref` names, while the conversation shows it: held by this page, not
 * taken back and not from someone the reader ignores. A row read back from an
 * archive, or kept after its room was left, has only its place in the room's
 * order. A room made again numbers its lines afresh, so `says` tells the line
 * from another with its number. */
export function useSaidLine(
	convKey: string,
	ref: LineRef,
	room: boolean,
	says: (line: ChatItem) => boolean,
): ChatItem | null {
	return useRoomsState((state) => {
		const history = state.histories.get(convKey) ?? [];
		const item = history.findLast((row): row is ChatItem =>
			row.kind === "chat" && (room ? row.lineId ?? row.order : row.number) === ref.id &&
			sameName(row.from, ref.from) && says(row)
		);
		const shown = item != null && !item.withdrawn && item.withdrawal == null &&
			!silencedByIgnore(item, state.ignored);
		return shown ? item : null;
	});
}

/** Resolve the exact public watch. A known line or withdrawal is authoritative.
 * A standing session supplies the posted link when this page has no line. */
export function turnLink(history: readonly Item[], ref: LineRef, room: boolean, retained?: string): string | undefined {
	const item = lineNamed(history, ref, room);
	if (item == null) return retained;
	if (item.withdrawn || !sameName(item.from, ref.from)) return undefined;
	const posted = item.links?.find(([kind]) => kind === TRANSCRIPT_KIND)?.[1];
	return retained == null || retained === posted ? posted : undefined;
}

export function useTurnPlace(turn: TurnPlace | null, watchedLink?: string): LivePlace | null {
	return usePublicTurnPlace(useLivePlace(), turn, watchedLink);
}

export function usePublicTurnPlace(
	parent: LivePlace | null,
	turn: TurnPlace | null,
	watchedLink?: string,
): LivePlace | null {
	const ref = turn?.line;
	const line = useRoomsState((state) => {
		if (ref == null || parent?.conv == null || watchedLink == null) return undefined;
		return turnLink(state.histories.get(parent.conv) ?? [], ref, parent.room != null, watchedLink);
	});
	return parent == null ? null : { ...parent, poster: ref?.from ?? parent.poster, line, lineThread: undefined };
}
