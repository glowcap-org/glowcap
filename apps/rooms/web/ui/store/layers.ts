// What stands over the page: Settings, Help, the cards, and which of them the
// reader sees while several are open.
//
// Some take turns. Settings waits, still open, behind Help or a card, and comes
// back when that is gone. Others stand together, as an error's card does over
// the card it came from. Both rules are the tables here.

import type { DirId } from "../rooms/directory.ts";
import type { MemberRef } from "../rooms/member_ref.ts";
import type { PageProjection } from "./projection.ts";

/** The room card's tab a control asks for. */
export type ConversationPane = "about" | "bridge" | "capabilities";

export type Layer =
	| { readonly kind: "settings" }
	| { readonly kind: "help" }
	/** `leaving` opens the card already asking to leave. */
	| { readonly kind: "directory"; readonly dir: DirId; readonly leaving: boolean }
	| { readonly kind: "member"; readonly about: MemberRef }
	/** The conversation on screen. `request` differs each time it is asked for,
	 * so asking again while the card is up starts it over. */
	| {
		readonly kind: "conversation";
		readonly pane: ConversationPane;
		readonly leaving: boolean;
		readonly request: number;
	}
	/** The rest of a long refusal. */
	| { readonly kind: "error"; readonly title: string; readonly text: string };

export type LayerKind = Layer["kind"];
export type LayerOf<K extends LayerKind> = Extract<Layer, { kind: K }>;

export interface Layers {
	readonly open: readonly Layer[];
	/** The dialogs in the document, which includes one still closing. */
	readonly drawn: ReadonlySet<LayerKind>;
}

export const NO_LAYERS: Layers = { open: [], drawn: new Set() };

type Table = Readonly<Partial<Record<LayerKind, readonly LayerKind[]>>>;

const OVER_SETTINGS: readonly LayerKind[] = ["help", "directory", "member", "conversation"];

/** What opening each one closes besides its own kind and an error's card, which
 * belongs to what it came from. A person's card and a directory's stand
 * together, because the person's card links to the directory. */
const CLOSES: Table = {
	settings: OVER_SETTINGS,
	conversation: ["directory", "member"],
};

/** What each one waits behind until it has left the document, so the dialog
 * leaving hands the focus back before the next one takes it. */
const WAITS_BEHIND: Table = {
	settings: OVER_SETTINGS,
	conversation: ["directory"],
};

export function layerOf<K extends LayerKind>(layers: Layers, kind: K): LayerOf<K> | null {
	return layers.open.find((layer): layer is LayerOf<K> => layer.kind === kind) ?? null;
}

/** Whether `kind` is open with nothing it waits behind. */
export function inFront(layers: Layers, kind: LayerKind): boolean {
	return layerOf(layers, kind) != null &&
		!WAITS_BEHIND[kind]?.some((other) => layers.drawn.has(other) || layerOf(layers, other) != null);
}

export type LayerAct =
	| { readonly act: "open"; readonly layer: Layer }
	/** Closing Settings closes what stands over it. */
	| { readonly act: "close"; readonly kind: LayerKind }
	| { readonly act: "closeAll" }
	/** A dialog entered the document, or finished leaving it. */
	| { readonly act: "drawn"; readonly kind: LayerKind; readonly drawn: boolean };

export function layersAfter(layers: Layers, act: LayerAct): Layers {
	const without = (kind: LayerKind, others: readonly LayerKind[] = []) =>
		layers.open.filter((layer) => ![kind, "error", ...others].includes(layer.kind));
	switch (act.act) {
		case "open":
			return { ...layers, open: [...without(act.layer.kind, CLOSES[act.layer.kind]), act.layer] };
		case "close":
			if (layerOf(layers, act.kind) == null) return layers;
			return { ...layers, open: act.kind === "settings" ? [] : without(act.kind) };
		case "closeAll":
			return layers.open.length === 0 ? layers : { ...layers, open: [] };
		case "drawn": {
			if (layers.drawn.has(act.kind) === act.drawn) return layers;
			const drawn = new Set(layers.drawn);
			if (act.drawn) drawn.add(act.kind);
			else drawn.delete(act.kind);
			return { ...layers, drawn };
		}
	}
}

export function dispatchLayer(projection: PageProjection, act: LayerAct): void {
	const { layers } = projection.get();
	const next = layersAfter(layers, act);
	if (next !== layers) projection.set({ layers: next });
}

export function openLayer(projection: PageProjection, layer: Layer): void {
	dispatchLayer(projection, { act: "open", layer });
}

export function closeLayer(projection: PageProjection, kind: LayerKind): void {
	dispatchLayer(projection, { act: "close", kind });
}

export function closeLayers(projection: PageProjection): void {
	dispatchLayer(projection, { act: "closeAll" });
}
