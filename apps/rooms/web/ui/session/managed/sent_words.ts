// The words a change asked to say, read from the request the session keeps for
// it, and whether letting the change go gives them back. The recovery card's
// question and the composer read the same two answers.
import type { RoomsManagedCommand } from "../../../../../../zig-out/wasm/rooms/rooms_browser.js";
import { readPlace } from "../../../../lib/room/thread_line.ts";
import type { SentWords } from "../../store/ended_changes.ts";
import { isRetainedCommandIntent } from "./admission.ts";
import type { Ended, ReceiptVerdict } from "./effects_link.ts";
import { SESSION_COMMAND_REQUIREMENTS } from "../../../../lib/session_content_data.ts";
import type { ChangeKind, LetGoReturns } from "../../../../lib/text/recovery.ts";

/** The words of a send of a new line, as the session keeps its request
 * (`intent`): a line's words with its place, or the caption of a post of
 * files with how many files it sent. An act, a change of a line, and a send
 * of no words and no files have none. The
 * request holds the words as they were sent, after a command such as `/shrug`
 * or an audience prefix changed what was typed, and they go again as written
 * while they are unchanged. */
export function intentWords(intent: unknown): SentWords | undefined {
	let conversation: unknown;
	let text: unknown;
	let place: unknown;
	let files = 0;
	if (isRetainedCommandIntent(intent)) {
		const act = intent[3][4];
		if (intent[2] !== "say" || (act != null && act !== "")) return undefined;
		[conversation, text, , , , place] = intent[3];
	} else if (intent != null && typeof intent === "object" && "upload" in intent && intent.upload === "post") {
		conversation = "conversation" in intent ? intent.conversation : undefined;
		text = "caption" in intent ? intent.caption : undefined;
		place = "place" in intent ? intent.place : undefined;
		files = "files" in intent && Array.isArray(intent.files) ? intent.files.length : 0;
	}
	if (typeof conversation !== "string" || typeof text !== "string" || (text === "" && files === 0)) return undefined;
	const where = readPlace(place);
	return {
		conversation,
		text,
		...(where == null ? {} : { place: where }),
		...(files === 0 ? {} : { files }),
	};
}

/** The kind of change the session keeps the request `intent` for, by its
 * command's name, with a post of files as `upload` and a change of a line's
 * files as `refileLine`, or empty when the page holds no request. */
export function intentKind(intent: unknown): ChangeKind | "" {
	if (isRetainedCommandIntent(intent)) return isCommandName(intent[2]) ? intent[2] : "";
	if (intent == null || typeof intent !== "object" || !("upload" in intent)) return "";
	return intent.upload === "post" ? "upload" : "refileLine";
}

/** Whether `name` is the catalog's name for a session command. */
function isCommandName(name: string): name is keyof typeof SESSION_COMMAND_REQUIREMENTS {
	return Object.hasOwn(SESSION_COMMAND_REQUIREMENTS, name);
}

/** The words `request` asked to say (`intentWords`). Read before its
 * operation is finished, which frees the request. */
export function sentWords(request: Pick<RoomsManagedCommand, "originalIntent">): SentWords | undefined {
	return intentWords(request.originalIntent());
}

/** Whether a send let go as `verdict` gives its words back to its message box.
 * Every send but one that went through does: the room's lines hold the copy of
 * none of them (`holdsCopy`). Words given back for one that may have gone
 * through leave the box again once its copy arrives while they are unchanged.
 * One handled in another window gives them back there, if anywhere. */
export function givesWordsBack(verdict: Ended["verdict"]): boolean {
	return verdict !== "result-expired" && verdict !== "elsewhere";
}

/** What letting go of the change that asked `intent`, as `verdict`, gives
 * back to its message box, or null when it gives nothing back. */
export function letGoReturns(verdict: ReceiptVerdict, intent: unknown): LetGoReturns | null {
	const words = intentWords(intent);
	if (words == null || !givesWordsBack(verdict)) return null;
	return { words: words.text !== "", files: (words.files ?? 0) > 0 };
}
