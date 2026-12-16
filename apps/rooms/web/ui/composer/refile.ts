// A change of a line's words and files that is pressed again after the line's
// files changed, perhaps because the first press landed after all.
import type { AttachmentView } from "../conversation.ts";

type Named = Pick<AttachmentView, "name" | "size">;

const same = (a: Named, b: Named) => a.name === b.name && a.size === b.size;

/** Whether `line` shows what the change writes: its words, the files it
 * keeps, and the files it adds, in any order. */
export function showsRefile(
	line: { readonly text: string; readonly attachments?: readonly AttachmentView[] },
	change: { readonly text: string; readonly keeping: readonly Named[]; readonly files: readonly Named[] },
): boolean {
	if (line.text !== change.text) return false;
	const left = [...(line.attachments ?? [])];
	for (const files of [change.keeping, change.files]) {
		for (const file of files) {
			const at = left.findIndex((shown) => same(shown, file));
			if (at < 0) return false;
			left.splice(at, 1);
		}
	}
	return left.length === 0;
}

/** The line's current `files` for the ones a change keeps: the same file
 * where the line still has it, and otherwise one with its name and size that
 * no other kept file took. A kept file the line no longer has is left out. */
export function keptNow(files: readonly AttachmentView[], keeping: readonly AttachmentView[]): AttachmentView[] {
	const taken = new Set<number>();
	const now = keeping.map((kept) => {
		const file = files.find((shown) => shown.id === kept.id);
		if (file != null) taken.add(file.id);
		return file;
	});
	return keeping.flatMap((kept, at) => {
		const file = now[at] ?? files.find((shown) => !taken.has(shown.id) && same(shown, kept));
		if (file == null) return [];
		taken.add(file.id);
		return [file];
	});
}
