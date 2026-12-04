// Room rosters reduced from session activity.
//
// A page that attaches to a session with history reads what already happened
// one event at a time. Each presence event was true of its own moment, so a
// roster drawn between two of them shows a room as it was hours ago and then
// corrects itself in front of the reader. This owner keeps a roster to itself
// while the page catches up and publishes it once the page has read the last
// event that already happened.
import { applyRoomPresence, type Presence, type RoomMemberState } from "../../../../lib/room/presence.ts";
import * as store from "../../store.ts";
import type { PageProjection } from "../../store/projection.ts";

type Roster = ReadonlyMap<string, RoomMemberState>;
type ForgottenOffline = { readonly name: string; readonly otherNameLeft?: true };

export class ActivityRosters {
	readonly #projection: PageProjection;
	readonly #held = new Map<string, Roster>();
	readonly #offlineBeforeGap = new WeakSet<RoomMemberState>();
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
		const knownOffline = member?.online === false && !this.#offlineBeforeGap.has(member);
		const wasOffline = presence.kind === "join" && (
			knownOffline ||
			(grouped === "said" && forgotten != null && forgotten.name !== presence.name &&
				forgotten.name.toLowerCase() === presence.name.toLowerCase())
		);
		const roster = applyRoomPresence(previous, presence);
		if (presence.kind === "leave") {
			if (grouped === "silent" && knownOffline) {
				this.#forgottenOffline.set(roster, { name: presence.name });
			} else if (
				grouped === "said" && forgotten != null && !forgotten.otherNameLeft &&
				forgotten.name.toLowerCase() !== presence.name.toLowerCase()
			) {
				this.#forgottenOffline.set(roster, { name: forgotten.name, otherNameLeft: true });
			}
		}
		if (replayed) this.#held.set(key, roster);
		else this.#publish(new Map([[key, roster]]));
		return wasOffline;
	}
	/** Keep the roster visible after missing activity. Its offline rows can
	 * describe a return again once a fresh notice replaces them. */
	activityGap(): void {
		this.#forgottenOffline = new WeakMap();
		for (const rosters of [this.#projection.get().members, this.#held]) {
			for (const roster of rosters.values()) {
				for (const member of roster.values()) {
					if (!member.online) this.#offlineBeforeGap.add(member);
				}
			}
		}
	}
	/** The membership that heard this room's roster ended. */
	forget(key: string): void {
		this.#held.delete(key);
	}
	/** The page has read everything that already happened. */
	caughtUp(): void {
		if (this.#held.size === 0) return;
		const held = new Map(this.#held);
		this.#held.clear();
		this.#publish(held);
	}
	#publish(rosters: ReadonlyMap<string, Roster>): void {
		const next = new Map(this.#projection.get().members);
		// A conversation closed while the page caught up has no row to count for.
		for (const [key, roster] of rosters) if (store.getConv(this.#projection, key) != null) next.set(key, roster);
		this.#projection.set({ members: next });
	}
}
