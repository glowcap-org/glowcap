// Room rosters reduced from session activity.
//
// A page that attaches to a session with history reads what already happened
// one event at a time. Each presence event was true of its own moment, so a
// roster drawn between two of them shows a room as it was hours ago and then
// corrects itself in front of the reader. This owner keeps a roster to itself
// while the page catches up and publishes it once the page has read the last
// event that already happened.
import { applyRoomPresence, type Presence, type RoomMemberState } from "../../../../../lib/room/presence.ts";
import { sameName } from "../../../../../lib/limits.ts";
import * as store from "../../../store.ts";
import type { PageProjection } from "../../../store/projection.ts";

type Roster = ReadonlyMap<string, RoomMemberState>;
type ForgottenOffline = { readonly name: string; readonly otherNameLeft?: true };

export class ActivityRosters {
	readonly #projection: PageProjection;
	#held = new Map<string, Roster>();
	// The reducer replaces row objects on an offline notice. Keep evidence
	// only for the rows this uninterrupted stream actually observed.
	#observedOffline = new WeakSet<RoomMemberState>();
	// A room silently removes the old spelling before a nickname comes
	// online. A seated member taking that name also leaves under their
	// previous nickname before joining under the new one.
	#forgottenOffline = new WeakMap<Roster, ForgottenOffline>();
	constructor(projection: PageProjection) {
		this.#projection = projection;
	}
	/** Read one room line and reduce any presence it carries. A replayed event
	 * changes only the held roster. Report whether a joining nickname was
	 * known offline, including under its previous spelling. */
	apply(key: string, presence: Presence | undefined, replayed: boolean, grouped?: "silent" | "said"): boolean {
		const previous = this.#held.get(key) ?? store.membersOf(this.#projection, key);
		const forgotten = this.#forgottenOffline.get(previous);
		if (forgotten != null) this.#forgottenOffline.delete(previous);
		if (presence == null) return false;
		const member = presence.kind === "join" || presence.kind === "leave" ? previous.get(presence.name) : undefined;
		const knownOffline = member != null && this.#observedOffline.has(member);
		const wasOffline = presence.kind === "join" && (
			knownOffline ||
			(grouped === "said" && forgotten != null && forgotten.name !== presence.name &&
				sameName(forgotten.name, presence.name))
		);
		const roster = applyRoomPresence(previous, presence);
		if (roster === previous) return wasOffline;
		if (presence.kind === "offline") {
			for (const name of presence.names) {
				const offline = roster.get(name);
				if (offline != null) this.#observedOffline.add(offline);
			}
		}
		if (presence.kind === "leave") {
			if (grouped === "silent" && knownOffline) {
				this.#forgottenOffline.set(roster, { name: presence.name });
			} else if (
				grouped === "said" && forgotten != null && !forgotten.otherNameLeft &&
				!sameName(forgotten.name, presence.name)
			) {
				this.#forgottenOffline.set(roster, { name: forgotten.name, otherNameLeft: true });
			}
		}
		if (replayed) this.#held.set(key, roster);
		else this.#publish(new Map([[key, roster]]));
		return wasOffline;
	}
	/** Missing activity invalidates return evidence. Keep the roster visible
	 * until the room sends an update. */
	activityGap(): void {
		this.#observedOffline = new WeakSet();
		this.#forgottenOffline = new WeakMap();
	}
	/** Take the room's roster over the end of a membership another one follows
	 * at once. Returns what puts it back. */
	hold(key: string): () => void {
		const held = this.#held.get(key);
		const shown = this.#projection.get().members.get(key);
		return () => {
			if (held != null) this.#held.set(key, held);
			if (shown != null) this.#publish(new Map([[key, shown]]));
		};
	}
	/** The membership that heard this room's roster ended. */
	forget(key: string): void {
		this.#held.delete(key);
	}
	/** The page has read everything that already happened. */
	caughtUp(): void {
		if (this.#held.size === 0) return;
		const held = this.#held;
		this.#held = new Map();
		this.#publish(held);
	}
	#publish(rosters: ReadonlyMap<string, Roster>): void {
		const { members, convs } = this.#projection.get();
		let next: Map<string, Roster> | undefined;
		for (const [key, roster] of rosters) {
			if (!convs.has(key) || members.get(key) === roster) continue;
			next ??= new Map(members);
			next.set(key, roster);
		}
		if (next) this.#projection.set({ members: next });
	}
}
