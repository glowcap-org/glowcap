// One card's part of the page's layers: what it is open on, and whether it is
// drawn. The card says when it is in the document, so one that waits its turn
// knows when this has finished leaving.

import { useLayoutEffect } from "react";
import { useRoomsProjection, useRoomsState } from "../hooks.ts";
import { useHeldModal } from "./modal.ts";
import { dispatchLayer, inFront, type LayerKind, type LayerOf, layerOf } from "../store/layers.ts";

export function useLayerOpen(kind: LayerKind): boolean {
	return useRoomsState((state) => layerOf(state.layers, kind) != null);
}

export function useLayer<K extends LayerKind>(kind: K): {
	layer: LayerOf<K> | null;
	/** Open, with nothing it waits behind. */
	open: boolean;
	/** Keep the card while it waits. */
	retain: boolean;
	held: boolean;
	onExited: () => void;
} {
	const projection = useRoomsProjection();
	const layer = useRoomsState((state) => layerOf(state.layers, kind));
	const open = useRoomsState((state) => inFront(state.layers, kind));
	const retain = layer != null;
	const { held, onExited } = useHeldModal(open, retain);
	useLayoutEffect(() => {
		dispatchLayer(projection, { act: "drawn", kind, drawn: held });
		return () => dispatchLayer(projection, { act: "drawn", kind, drawn: false });
	}, [projection, kind, held]);
	return { layer, open, retain, held, onExited };
}
