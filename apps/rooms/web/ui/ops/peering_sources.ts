// The rooms the peering pane offers to publish.
import { directoryName } from "../state/rooms/directory_name.ts";
import type { DirId } from "../rust/directory_id.ts";
import type { Conv } from "../state/chat/conversation.ts";
import type { DirView } from "../state/rooms/directory.ts";
import type { PeeringSource } from "../state/operations/capabilities.ts";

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
