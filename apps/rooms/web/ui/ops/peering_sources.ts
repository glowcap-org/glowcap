// The rooms the peering pane offers to publish.
import type { Conv } from "../rooms/conversation.ts";
import type { DirId, DirView } from "../rooms/directory.ts";
import { directoryName } from "../content/text.ts";
import type { PeeringSource } from "./capabilities.ts";

/** The rooms this tab could publish into the peering capability's directory:
 * rooms with held durable entrances on another connected directory, in
 * conversation order. */
export function peeringSourcesOf(
	convs: ReadonlyMap<string, Conv>,
	target: DirId | null,
	home: DirId | null,
	dirs: ReadonlyMap<DirId, DirView>,
): PeeringSource[] {
	const sources: PeeringSource[] = [];
	for (const conv of convs.values()) {
		if (conv.type !== "room" || conv.dir === target || conv.linkToken == null) continue;
		if (dirs.get(conv.dir)?.session !== "connected") continue;
		sources.push({ key: conv.key, room: conv.id, directory: directoryName(conv.dir, home) });
	}
	return sources;
}
