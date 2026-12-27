/** The site films the running viewer from a separate Deno workspace.
 * Keep that view independent of the renderer and simulation packages. */
type Point = { x: number; y: number };

export interface ViewerInspection {
	engine?: {
		clock: { snapshot(): { t: number; duration: number } };
		seekTo(t: number): void;
		orderedPeers(): readonly { peer: { label: string }; position: Point }[];
		orderedMessages(): readonly {
			messageInFlight: { sessionId: string; sentT: number; arrivalT: number };
			position: Point;
		}[];
	} | null;
	selection?: { anchor: { kind: string } | null };
}

export interface ViewerViewport {
	toScreen(x: number, y: number): Point;
}
