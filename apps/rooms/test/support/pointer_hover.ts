// What a stylesheet draws without asking whether the reader has a pointer
// that hovers. Touch keeps :hover on whatever was last tapped, so a wash
// under :hover outside a `(hover: hover)` query stays on after a tap.

const POINTER = "@media (hover: hover) {";

/** `css` with every block that answers only a pointer that hovers taken out. */
export function withoutPointerHover(css: string): string {
	let rest = css;
	for (let at = rest.indexOf(POINTER); at >= 0; at = rest.indexOf(POINTER)) {
		let depth = 0;
		let end = at + POINTER.length - 1;
		for (; end < rest.length; end++) {
			if (rest[end] === "{") depth++;
			else if (rest[end] === "}" && --depth === 0) break;
		}
		rest = rest.slice(0, at) + rest.slice(end + 1);
	}
	return rest;
}
