// Where a picked, pasted or dropped file goes, and what the composer says of it.
// Rust owns the submitted files.
import type { DragEvent } from "react";
import * as state from "../../state/all.ts";
import { MAX_MESSAGE_FILES } from "../../../../lib/generated/application_data.ts";
import type { RoomsTab } from "../../session/tab.ts";
import { useAppActs } from "../../state/app_acts.ts";
import { conversationTakesFiles } from "../../state/chat/conversation.ts";
import { filesLeftOut, filesNotCarried, tooManyFiles } from "../../../../lib/text/attached.ts";

const carriesFiles = (carried: DataTransfer) => carried.types.includes("Files");

/** Whether a drag carries files over the element that hears it. A dialog's
 * events also reach the component that opened it, which the dialog covers. */
export function filesOver(event: DragEvent): boolean {
	return carriesFiles(event.dataTransfer) && event.currentTarget.contains(event.target as Node);
}

/** Refuse a file dropped where nothing on the page takes it, so the browser
 * never opens it. A message field that takes the file has
 * answered by the time this hears of it, and a file control answers for itself. */
export function refuseStrayFiles(): void {
	const refuse = (event: globalThis.DragEvent) => {
		const { dataTransfer, target } = event;
		if (event.defaultPrevented || dataTransfer == null || !carriesFiles(dataTransfer)) return;
		if (target instanceof Element && target.matches("input[type=file]:enabled")) return;
		event.preventDefault();
		dataTransfer.dropEffect = "none";
	};
	for (const type of ["dragover", "drop"] as const) document.addEventListener(type, refuse);
}

/** Answer files dropped on an element, for the draft at `thread`, while it
 * `takes` them. */
export function useFileDrop(takes: boolean, thread?: string) {
	const app = useAppActs();
	/** Answer the drag, unless a field inside this one already has. */
	const taken = (event: DragEvent) => {
		if (!takes || event.defaultPrevented || !filesOver(event)) return false;
		event.preventDefault();
		return true;
	};
	return {
		over: taken,
		drop(event: DragEvent) {
			if (taken(event)) app.addFiles([...event.dataTransfer.files], thread);
		},
	};
}

/** The files a paste is for. Copied words win over a picture of them, which a
 * spreadsheet puts beside its cells. A file manager's words are only the names
 * or paths of the files it copied. */
export function pastedFiles(copied: DataTransfer): File[] {
	const files = [...copied.files];
	const words = copied.getData("text/plain").split(/\r?\n/).filter((line) => line.trim() !== "");
	return words.every((line) => files.some(({ name }) => named(line, name))) ? files : [];
}

/** Whether `line` is a file's name, or a path or address that ends in it. */
function named(line: string, name: string): boolean {
	const last = line.trim().split(/[\\/]/).pop();
	return last === name || last === encodeURIComponent(name);
}

/** Put files on the draft, whichever way they arrived: the picker, a paste,
 * or a drop. This is the one admission for all three, so a conversation
 * that has no way to carry a file answers them all the same way: the attach
 * control is absent there, and a file that arrives anyway is told why in the
 * log rather than silently ignored. */
export function addFiles(tab: RoomsTab, files: readonly File[], thread?: string): void {
	const store = tab.store;
	if (files.length === 0) return;
	const conv = state.activeConv(store);
	if (!conversationTakesFiles(conv)) {
		state.deliverActive(
			store,
			state.sysItem(store, filesNotCarried(conv?.type === "room" ? conv.bridge?.badge ?? null : null)),
		);
		return;
	}
	const key = conv == null ? null : state.draftKey(conv.key, thread);
	const { files: added, keeping = [] } = state.draftFor(store, key);
	const room = MAX_MESSAGE_FILES - keeping.length - added.length;
	if (room <= 0) {
		state.deliverActive(
			store,
			state.sysItem(
				store,
				tooManyFiles(MAX_MESSAGE_FILES),
			),
		);
		return;
	}
	state.addDraftFiles(store, files.slice(0, room), key);
	const over = files.length - room;
	if (over > 0) {
		state.deliverActive(
			store,
			state.sysItem(
				store,
				filesLeftOut(MAX_MESSAGE_FILES, over),
			),
		);
	}
}
