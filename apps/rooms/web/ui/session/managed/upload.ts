// A line's words and files, prepared as one upload for the session: a new line,
// or a change of a line that keeps some of its files.
import { conversationById } from "./conversation_lookup.ts";
import { conversationIdentity } from "./model.ts";
import type { ManagedRoomsSession } from "./session.ts";
import type { ManagedOperation } from "./operation.ts";
import { applicationModule } from "../../application.ts";
import { pickedSource } from "../../file_source.ts";
import { LocalRefusal } from "../../../../lib/text/failure.ts";
import type { RoomsBrowserSource } from "../../../../../../zig-out/wasm/rooms/rooms_browser.js";

/** Prepare the upload of `text` and `files` to the conversation `id` as the
 * change `operation`: a new line at `place`, or a change of the line `line`
 * that keeps its files at the positions `keep`. The preparation refuses when
 * the conversation or the line changed since the gesture began. */
export async function upload(
	session: ManagedRoomsSession,
	operation: string,
	id: string,
	text: string,
	previews: readonly string[],
	files: readonly File[],
	place: string,
	line?: number,
	keep: number[] = [],
): Promise<ManagedOperation> {
	const original = conversationById(session.current, id);
	if (original == null) throw new LocalRefusal("conversation-gone");
	const identity = conversationIdentity(original);
	const originalLine = line == null ? undefined : original.lines?.find((row) => row.id === line)?.handle;
	session.effects.reserve(operation, line == null ? "say" : "editLine", [
		id,
		...(line == null ? [] : [String(line)]),
	]);
	return await session.perform(
		operation,
		async (workspace) => {
			const snapshot = await session.readNow();
			const current = conversationById(snapshot, id);
			if (
				current == null || conversationIdentity(current) !== identity ||
				(line != null && current.lines?.find((row) => row.id === line)?.handle !== originalLine)
			) {
				throw new LocalRefusal("message-selection-changed");
			}
			// Each preparation reads the picked files again, because wasm
			// consumes a source wrapper during argument conversion.
			const wrappers: RoomsBrowserSource[] = [];
			try {
				for (const file of files) {
					const source = await pickedSource(file);
					wrappers.push(
						new (applicationModule().RoomsBrowserSource)(
							source.name,
							source.mime,
							source.size ?? file.size,
							source.width ?? 0,
							source.height ?? 0,
							source.read,
						),
					);
				}
				return workspace().prepareUpload(
					operation,
					snapshot.revision,
					id,
					text,
					JSON.stringify(previews),
					wrappers.splice(0),
					line == null ? undefined : String(line),
					new Uint32Array(keep),
					place,
				);
			} finally {
				for (const wrapper of wrappers) wrapper.free();
			}
		},
	);
}
