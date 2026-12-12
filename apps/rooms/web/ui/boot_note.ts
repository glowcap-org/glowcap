// What the opening screen says while it is up.
//
// Two lines, and they are not the same kind of thing. The note is the truth
// about the wait: this page runs a peer, and building one is not the same wait
// as reaching a room server, so the line names whichever is actually
// happening. Nothing decorative goes in it, because it is the only thing on
// screen a reader can use to tell a slow network from a stuck page.
//
// A quiet aside accompanies the mark while the app opens. The status
// carries the information assistive technology announces. As soon as there
// is a delay to explain, the aside gives way to the reason and the action.

import { bootNote, type BootPhase, bootStillOpening, bootStillOpeningStatic } from "../../lib/text/boot.ts";
import { servedByRooms } from "./page_base.ts";
import { bootReload } from "../../lib/text/session.ts";

export type { BootPhase };

function note(): HTMLElement | null {
	return document.querySelector("#boot .boot-note");
}

/** page.html's own first line, kept before any phase replaces it. A covered
 * reload puts it back, because it is the first thing the next document says. */
export const firstBootNote = typeof document === "undefined" ? "" : note()?.textContent ?? "";
const firstBootAside = typeof document === "undefined"
	? ""
	: document.querySelector("#boot .boot-aside")?.textContent ?? "";

/** Say which wait this is.
 *
 * Moving on retires the reason the last wait gave for taking so long. It
 * belonged to a wait that has now ended, and leaving it under a line about the
 * next one reads as a fault in that one. */
export function noteBootPhase(phase: BootPhase): void {
	const line = note();
	if (line !== null) line.textContent = bootNote[phase];
	clearBootDelay();
}

export function clearBootDelay(surface: ParentNode | null = document.getElementById("boot")): void {
	surface?.querySelectorAll(".boot-why, .boot-reload").forEach((item) => item.remove());
}

export function restoreBootAside(surface: ParentNode): void {
	const line = surface.querySelector(".boot-aside");
	if (line) line.textContent = firstBootAside;
}

/** Say on the opening screen why it is still up. The screen is page.html's own
 * markup, so this speaks to it directly: the note line turns patient, and one
 * detail line carries the newest reason. Recovery needs no undoing, because
 * the screen comes down through the ordinary handoff once the peer answers. */
export function noteBootDelay(why: string | null, reload: () => void): void {
	document.querySelector("#boot .boot-aside")?.replaceChildren();
	const line = note();
	const status = servedByRooms() ? bootStillOpening : bootStillOpeningStatic;
	if (line !== null && line.textContent !== status) line.textContent = status;
	const wait = document.querySelector("#boot .boot-wait");
	if (wait === null) return;
	const copy = wait.querySelector(".boot-copy");
	if (why != null && copy !== null) {
		let detail = copy.querySelector(".boot-why");
		if (detail === null) {
			detail = document.createElement("p");
			detail.className = "boot-why";
			copy.append(detail);
		}
		if (detail.textContent !== why) detail.textContent = why;
	}
	// A wait with a reason is one a reader may want to restart. Reloading is
	// always safe here: nothing has opened yet.
	if (wait.querySelector(".boot-reload") === null) {
		const act = document.createElement("button");
		act.type = "button";
		act.className = "button boot-reload";
		act.dataset.variant = "quiet";
		act.dataset.size = "normal";
		act.textContent = bootReload;
		act.addEventListener("click", reload, { once: true });
		wait.append(act);
	}
}
