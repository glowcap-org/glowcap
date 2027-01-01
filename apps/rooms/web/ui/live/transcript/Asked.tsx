// What a person asked, as a transcript's opened view draws it: the line it
// was, drawn as the conversation draws it, so the record opens on the ask a
// reader recognizes. The entry names the line it came from, so an ask the
// reader made stands at the far edge in their color, and another member's
// stands on the left with their avatar, their name over it and the time they
// said it under it. An entry that names no line, such as a prompt sent from
// the session, is never the reader's in a room. The entry's title is the
// words asked, so a share that keeps the body back still shows them. The files
// come from the line itself, because the record holds none.
import type { LineRef } from "../../../../lib/live/line_ref.ts";
import type { TranscriptEntry } from "../../../../lib/live/transcript.ts";
import { liveAskedFiles, liveYouAsked } from "../../../../lib/text/live_opened.ts";
import { Avatar } from "../../controls/Avatar.tsx";
import { LineRow } from "../../message/LineRow.tsx";
import { RichText } from "../../message/RichText.tsx";
import { fmtTime } from "../../content/text.ts";
import { sameName } from "../../../../lib/limits.ts";
import { LineFiles } from "../../message/LineFiles.tsx";
import { type ChatItem, silencedByIgnore } from "../../state/chat/conversation.ts";
import { useRoomsState } from "../../state/use_state.ts";
import { type LivePlace, useLivePlace } from "../place.ts";
import { titleAtBound } from "./title.ts";

/** How an ask stands for the reader at `place`, given who said the line it
 * came from, or null when the record names none: the reader's own with no
 * name over it, or another member's under theirs. Outside any line no ask is
 * the reader's. An ask that names no one in a room is another member's. In a
 * direct conversation it is the one member who is not the line's poster, so
 * it is the reader's unless the reader is the poster. */
export function askedAs(place: LivePlace | null, said: LineRef | null): { mine: boolean; who: string | null } {
	const who = said?.from ?? null;
	if (place == null) return { mine: false, who };
	if (place.room != null) {
		const mine = said?.author != null && place.seatAuthor === said.author;
		return { mine, who: mine ? null : who };
	}
	const mine = who == null
		? place.reader !== "" && !sameName(place.reader, place.poster)
		: sameName(who, place.reader);
	return { mine, who: mine ? null : who };
}

/** The line `ref` names, while the conversation shows it: held by this page, not
 * taken back and not from someone the reader ignores. A row read back from an
 * archive, or kept after its room was left, has only its place in the room's
 * order. A room made again numbers its lines afresh, so `says` tells the line
 * from another with its number. */
function useSaidLine(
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

/** The avatar beside an ask: none for the reader's own, the member's for
 * theirs, and an empty column where no one member is named, so every left
 * edge but the reader's is the bot's. */
function askerAvatar(mine: boolean, who: string | null) {
	if (mine) return undefined;
	return who == null ? <span className="avatar-chip live-avatar-gap" aria-hidden="true" /> : <Avatar name={who} />;
}

/** The words asked. A record that holds none was asked with files alone. */
function AskedWords({ text, nick }: { text: string; nick: string }) {
	return text.trim() === "" ? <p>{liveAskedFiles}</p> : <RichText text={text} nick={nick} />;
}

/** `text` on one line, as a record titles what was asked. */
function flat(text: string): string {
	return text.replace(/[\s\p{Cc}\p{Cf}]+/gu, " ").trim();
}

/** The names of the files `line` carries, as a record of files alone titles them. */
function fileNames(line: ChatItem): string {
	return flat((line.attachments ?? []).map(({ name }) => name).join(", "));
}

/** The ask with the files its line carries, while this page holds that line.
 * A record of files alone goes by their names, which the files say themselves.
 * Words the reader has since taken out of the line were still asked. */
function AskedLine({ text, place, convKey, said }: {
	text: string;
	place: LivePlace;
	convKey: string;
	said: LineRef;
}) {
	const asked = flat(text);
	const namesFiles = (line: ChatItem) => {
		const names = fileNames(line);
		return asked === names || (titleAtBound(text) && names.startsWith(asked));
	};
	// An edited line no longer says what was asked, and nothing else tells.
	const line = useSaidLine(convKey, said, place.room != null, (line) => {
		const words = flat(line.text);
		return line.edited === true || namesFiles(line) || (asked === "" ? words === "" : words.startsWith(asked));
	});
	const filesAlone = line != null && (line.attachments?.length ?? 0) > 0 && (asked === "" || namesFiles(line));
	return (
		<>
			{!filesAlone && <AskedWords text={text} nick={place.reader} />}
			{line != null && <LineFiles item={line} convKey={convKey} />}
		</>
	);
}

export function Asked({ entry }: { entry: TranscriptEntry }) {
	const place = useLivePlace();
	const said = entry.said ?? null;
	const { mine, who } = askedAs(place, said);
	const { content } = entry;
	const sent = said == null ? null : new Date(said.at);
	const text = typeof content === "object" && "text" in content.body ? content.body.text : entry.title;
	return (
		<li className="live-entry" data-form="asked">
			<LineRow
				mine={mine}
				avatar={askerAvatar(mine, who)}
				who={who}
			>
				{mine && <span className="unseen">{liveYouAsked}</span>}
				<div className="bubble">
					{place?.conv == null || said == null
						? <AskedWords text={text} nick={place?.reader ?? ""} />
						: <AskedLine text={text} place={place} convKey={place.conv} said={said} />}
				</div>
				{sent != null && <time className="time" dateTime={sent.toISOString()}>{fmtTime(sent)}</time>}
			</LineRow>
		</li>
	);
}
