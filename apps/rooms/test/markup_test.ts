// The test support that reads an element out of rendered markup reads its
// attributes one at a time, never words inside an attribute's value.
import { assertEquals } from "./assert.ts";
import { attributes, pressState, tagAttributes } from "./support/markup.ts";

Deno.test("a word inside a quoted value is not an attribute", () => {
	const html = `<button class="button disabled" id="save" title='aria-disabled="true" disabled'>Save</button>`;
	const drawn = attributes(html, "save");
	assertEquals(drawn.has("disabled"), false, "a class naming disabled does not disable");
	assertEquals(drawn.has("aria-disabled"), false, "a title quoting an attribute does not set it");
	assertEquals(drawn.get("class"), "button disabled");
	assertEquals(pressState(html, "save"), "offered");
});

Deno.test("a valueless attribute and an empty one both read as present", () => {
	const drawn = tagAttributes(`<input id="field" disabled readonly="" value="">`);
	assertEquals([drawn.get("disabled"), drawn.get("readonly"), drawn.get("value")], ["", "", ""]);
	assertEquals(pressState(`<button id="go" disabled="">Go</button>`, "go"), "disabled");
	assertEquals(pressState(`<button id="go" disabled>Go</button>`, "go"), "disabled");
	assertEquals(tagAttributes(`<input readOnly="">`).has("readonly"), true, "a name reads as HTML reads it");
});

Deno.test("attribute order does not change what is read", () => {
	const first = attributes(`<button aria-disabled="true" type="button" id="go">Go</button>`, "go");
	const last = attributes(`<button id="go" type="button" aria-disabled="true">Go</button>`, "go");
	assertEquals([...first].sort(), [...last].sort());
	assertEquals(pressState(`<button aria-disabled="true" id="go">Go</button>`, "go"), "busy");
	assertEquals(pressState(`<button id="go" aria-disabled="true">Go</button>`, "go"), "busy");
});
