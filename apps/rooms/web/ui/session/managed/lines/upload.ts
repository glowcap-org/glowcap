// A line sent with files, or changed to carry others. Its operation is reserved
// before the first file is read, and every preparation reads them again.
import { applicationModule } from "../../../application.ts";
import { pickedSource } from "../../../content/file_source.ts";
import { LocalRefusal } from "../../../../../lib/text/failure.ts";
import type { RoomsBrowserSource } from "../../../../../../../zig-out/wasm/rooms/rooms_browser.js";
import { conversationById } from "../conversation_lookup.ts";
import { conversationIdentity } from "../model.ts";
import type { AttachmentView } from "../../../rooms/conversation.ts";
import type { ManagedOperation } from "../changes/operation.ts";
import type { ManagedRoomsSession } from "../session.ts";

/** Where the files a change keeps stand among those its line holds now: every
 * one, unless the reader chose. A room that changed the files names them anew,
 * so they are then found by what they are. Null when a file the line holds is
 * neither kept nor among those being added, because the reader never saw it,
 * or when one they kept is gone. */
export function keptFiles(
	change: { readonly keeping?: readonly AttachmentView[]; readonly files: readonly File[] },
	held: readonly AttachmentView[],
): number[] | null {
	const { keeping } = change;
	if (keeping == null) return held.map((_, at) => at);
	const named = held.flatMap((file, at) => keeping.some((kept) => kept.id === file.id) ? [at] : []);
	if (named.length === keeping.length) return named;
	const wanted = [...keeping];
	const at: number[] = [];
	for (const [index, file] of held.entries()) {
		const found = wanted.findIndex((kept) =>
			kept.name === file.name && kept.mime === file.mime && kept.size === file.size
		);
		if (found >= 0) {
			wanted.splice(found, 1);
			at.push(index);
		} else if (!change.files.some((added) => added.name === file.name && added.size === file.size)) return null;
	}
	return wanted.length === 0 ? at : null;
}

export async function uploadLine(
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
	], files.length > 0);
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
