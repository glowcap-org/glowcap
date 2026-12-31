// The page's look is a set of named steps in page.css and tokens.css: the
// corners, the keyboard's ring, and the pace of every change. A component that
// writes its own number instead drifts from its neighbors one literal at a
// time, so each sheet the page owns is read here for the numbers it may not
// write. tokens.css and mark.css are the site's too, and own their numbers.
import { assert } from "../support/assert.ts";

const UI = new URL("../../web/ui/styles/", import.meta.url);

function ownSheets(): Map<string, string> {
	const sheets = new Map<string, string>();
	for (const entry of Deno.readDirSync(UI)) {
		if (!entry.isFile || !entry.name.endsWith(".css")) continue;
		const text = Deno.readTextFileSync(new URL(entry.name, UI));
		sheets.set(entry.name, text.replace(/\/\*[\s\S]*?\*\//g, ""));
	}
	assert(sheets.size > 20, `the page's sheets were not found: ${[...sheets.keys()]}`);
	return sheets;
}

type Declaration = { sheet: string; selector: string; property: string; value: string };

function declarations(property: RegExp): Declaration[] {
	const found: Declaration[] = [];
	for (const [sheet, text] of ownSheets()) {
		for (const match of text.matchAll(/(?<=[\s;{])([a-z-]+)\s*:\s*([^;{}]*);/g)) {
			const [, name, value] = match;
			if (name == null || value == null || !property.test(name)) continue;
			const open = text.lastIndexOf("{", match.index);
			const start = Math.max(text.lastIndexOf("}", open), text.lastIndexOf("{", open - 1)) + 1;
			found.push({ sheet, selector: text.slice(start, open).trim(), property: name, value: value.trim() });
		}
	}
	assert(found.length > 0, `no ${property} declarations were read`);
	return found;
}

const where = (d: Declaration) => `${d.sheet} ${d.selector} { ${d.property}: ${d.value} }`;

Deno.test("every change on the page moves at a named pace", () => {
	// A loop's period is how fast a thing turns, not how fast a change lands,
	// and the reduced-motion floor is a near-zero that still fires transitionend.
	const literal = /(?<![\w.-])(?!0s\b|0\.01ms\b)\d*\.?\d+m?s\b/;
	const off = declarations(/^(transition|animation)(-duration)?$/).filter((d) =>
		!d.value.includes("infinite") && literal.test(d.value)
	);
	assert(off.length === 0, `name a --motion-* step instead:\n${off.map(where).join("\n")}`);
});

Deno.test("every corner on the page is a step of the radius scale", () => {
	// Three pixels and under is the drawing of a glyph (a chevron's tip, a
	// marker's end), not a surface's corner.
	const off = declarations(/^border(-[a-z]+)*-radius$/).filter((d) =>
		!d.value.includes("var(") && /(?<![\w.])([4-9]|\d{2,})px\b/.test(d.value)
	);
	assert(off.length === 0, `name a --radius-* step instead:\n${off.map(where).join("\n")}`);
});

Deno.test("every control the keyboard reaches wears the page's one ring", () => {
	const off = declarations(/^outline$/).filter((d) =>
		d.selector.includes(":focus") && !["var(--focus-ring)", "none", "0"].includes(d.value)
	);
	assert(off.length === 0, `draw --focus-ring and name a tone with outline-color:\n${off.map(where).join("\n")}`);
});
