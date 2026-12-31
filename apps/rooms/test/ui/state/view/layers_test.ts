// Which cards stand together over the page, which take turns, and which one is
// in front.
import { dirId } from "../../../../web/ui/rust/directory_id.ts";
import { assertEquals } from "../../../support/assert.ts";
import {
	inFront,
	type Layer,
	type LayerAct,
	type LayerKind,
	layersAfter,
	NO_LAYERS,
} from "../../../../web/ui/state/view/layers.ts";

const LAYERS: Readonly<Record<LayerKind, Layer>> = {
	settings: { kind: "settings" },
	help: { kind: "help" },
	directory: { kind: "directory", dir: dirId("home"), leaving: false },
	member: { kind: "member", about: { conv: "room", name: "ada" } },
	conversation: { kind: "conversation", pane: "about", leaving: false, request: 0 },
	error: { kind: "error", title: "Join", text: "refused" },
};
const opening = (kind: LayerKind): LayerAct => ({ act: "open", layer: LAYERS[kind] });
const after = (...acts: LayerAct[]) => acts.reduce(layersAfter, NO_LAYERS);
const kinds = (...acts: LayerAct[]) => after(...acts).open.map((layer) => layer.kind);

Deno.test("opening a card leaves open what it stands with and closes what it replaces", () => {
	const opened: readonly (readonly [first: LayerKind, then: LayerKind, open: readonly LayerKind[]])[] = [
		["settings", "help", ["settings", "help"]],
		["settings", "conversation", ["settings", "conversation"]],
		["help", "settings", ["settings"]],
		["member", "directory", ["member", "directory"]],
		["directory", "conversation", ["conversation"]],
		["member", "conversation", ["conversation"]],
		["conversation", "error", ["conversation", "error"]],
		["error", "member", ["member"]],
	];
	for (const [first, then, open] of opened) {
		assertEquals(kinds(opening(first), opening(then)), open, `${then} after ${first}`);
	}
});

Deno.test("closing Settings closes everything, and closing a card leaves Settings", () => {
	const both = [opening("settings"), opening("help")];
	assertEquals(kinds(...both, { act: "close", kind: "settings" }), []);
	assertEquals(kinds(...both, { act: "close", kind: "help" }), ["settings"]);
	const settings = after(opening("settings"));
	assertEquals(layersAfter(settings, { act: "close", kind: "help" }) === settings, true, "nothing was replaced");
});

Deno.test("Settings comes back only when the card over it has left the document", () => {
	const shown: LayerAct = { act: "drawn", kind: "help", drawn: true };
	const over = [opening("settings"), opening("help"), shown];
	const closing: LayerAct[] = [...over, { act: "close", kind: "help" }];
	assertEquals(inFront(after(...over), "settings"), false, "Help is over it");
	assertEquals(inFront(after(...closing), "settings"), false, "Help is still leaving");
	assertEquals(inFront(after(...closing, { act: "drawn", kind: "help", drawn: false }), "settings"), true);
	assertEquals(inFront(NO_LAYERS, "settings"), false, "it is not open");
});
