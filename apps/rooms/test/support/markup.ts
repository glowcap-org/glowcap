// Reading one element out of statically rendered markup: its opening tag, its
// attributes, and whether it takes a press.

import { assert } from "../assert.ts";

/** The opening tag of the element `id` names in `html`. */
function openingTag(html: string, id: string): string {
	const at = html.indexOf(`id="${id}"`);
	assert(at >= 0, `${id} is drawn: ${html}`);
	return html.slice(html.lastIndexOf("<", at), html.indexOf(">", at));
}

/** The attributes on the opening tag of the element `id` names in `html`. */
export function attributes(html: string, id: string): Map<string, string> {
	return new Map(
		[...openingTag(html, id).matchAll(/\s([\w-]+)(?:="([^"]*)")?/g)].map((match) => [match[1], match[2] ?? ""]),
	);
}

/** Whether the control `id` names takes a press: `offered`, `busy` while its
 * own work runs (it keeps the keyboard and refuses the press), or `disabled`. */
export function pressState(html: string, id: string): "offered" | "busy" | "disabled" {
	const drawn = attributes(html, id);
	if (drawn.has("disabled")) return "disabled";
	return drawn.get("aria-disabled") === "true" ? "busy" : "offered";
}
