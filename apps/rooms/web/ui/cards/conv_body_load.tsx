// How the conversation card's body arrives. The body is its own chunk, held
// by the card as its load (`useChunk`), so a failed fetch can be tried again.
// `LoadedBody` draws the body once it arrived, and what stands in its place
// until then.
import type { ComponentProps } from "react";
import { convBodyPart } from "../../../lib/text/conversation.ts";
import { loadConvBody } from "../chunks.ts";
import { type ChunkLoad, ChunkPending, useChunk } from "../chunk_load.tsx";

/** The card's body component, as its chunk exports it. */
export type Body = Awaited<ReturnType<typeof loadConvBody>>["default"];

/** The card's body graph. */
export type BodyLoad = ChunkLoad<Body>;

// The body is held state and not `lazy()`: a module that has arrived draws in
// the dialog's own first frame, and a failed fetch can be tried again. The
// fetch starts with the card so a first open finds the body.
export function useConvBody(open: boolean): { load: BodyLoad; again: () => void } {
	return useChunk(loadConvBody, open, "conversation-details-unavailable");
}

/** The body once it has arrived, and what stands in its place until then. */
export function LoadedBody({ load, again, ...props }: { load: BodyLoad; again: () => void } & ComponentProps<Body>) {
	if (load.state === "ready") return <load.Part {...props} />;
	return <ChunkPending load={load} again={again} part={convBodyPart} />;
}
