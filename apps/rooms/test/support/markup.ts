// Reading one element out of statically rendered markup: its opening tag, its
// attributes, and whether it takes a press.

import { assert } from "./assert.ts";

/** The opening tag of the element in `html` that carries `marker`, an
 * attribute written out whole, such as `id="save"`. */
function openingTag(html: string, marker: string): string {
	const at = html.indexOf(` ${marker}`);
	assert(at >= 0, `an element carries ${marker}: ${html}`);
	return html.slice(html.lastIndexOf("<", at), html.indexOf(">", at));
}

/** The attributes of an opening tag, read one at a time. A quoted value is
 * skipped whole, so a word inside it is never read as an attribute. A
 * valueless attribute reads as "", and a name reads in lower case, as HTML
 * reads it (React writes `readOnly`). */
export function tagAttributes(tag: string): Map<string, string> {
	const read = new Map<string, string>();
	const name = /[^\s"'<>/=]+/y;
	const unquoted = /[^\s"'<>=`]+/y;
	let at = tag.search(/\s/);
	if (at < 0) return read;
	const skipSpace = () => {
		while (at < tag.length && /[\s/]/.test(tag.charAt(at))) at++;
	};
	while (true) {
		skipSpace();
		name.lastIndex = at;
		const named = name.exec(tag);
		if (named == null) return read;
		at = name.lastIndex;
		skipSpace();
		let value = "";
		if (tag.charAt(at) === "=") {
			at++;
			skipSpace();
			const quote = tag.charAt(at);
			if (quote === '"' || quote === "'") {
				const end = tag.indexOf(quote, at + 1);
				assert(end > at, `a quoted value closes: ${tag}`);
				value = tag.slice(at + 1, end);
				at = end + 1;
			} else {
				unquoted.lastIndex = at;
				value = unquoted.exec(tag)?.[0] ?? "";
				at += value.length;
			}
		}
		read.set(named[0].toLowerCase(), value);
	}
}

/** The text of `html` with its tags left out. React writes `<` and `>` in text
 * and attributes as entities, so each one here opens or closes a tag. */
export function textOf(html: string): string {
	return html.split(/[<>]/).filter((_, part) => part % 2 === 0).join("");
}

/** The attributes on the opening tag of the element `id` names in `html`. */
export function attributes(html: string, id: string): Map<string, string> {
	return tagAttributes(openingTag(html, `id="${id}"`));
}

/** The attributes on the opening tag of the element in `html` that carries
 * `marker`, for an element drawn with no id. */
export function attributesWith(html: string, marker: string): Map<string, string> {
	return tagAttributes(openingTag(html, marker));
}

/** Whether the control `id` names takes a press: `offered`, `busy` while its
 * own work runs (it keeps the keyboard and refuses the press), or `disabled`. */
export function pressState(html: string, id: string): "offered" | "busy" | "disabled" {
	return pressStateOf(attributes(html, id));
}

/** Whether a control with the attributes `drawn` takes a press. */
export function pressStateOf(drawn: Map<string, string>): "offered" | "busy" | "disabled" {
	if (drawn.has("disabled")) return "disabled";
	return drawn.get("aria-disabled") === "true" ? "busy" : "offered";
}
