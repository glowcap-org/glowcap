import { describePresence, type PresenceDescription, type PresenceOutcome } from "../../../../lib/text/admission.ts";
// Presentation may summarize who came and went. Membership truth is reduced by
// the parent before this owner sees the notice, and the member list draws it.
// No timer changes authority.
import { MAX_ROSTER_SEEN } from "../../../../lib/generated/application_data.ts";
import type { Presence } from "../../../../lib/room/presence.ts";
import { dayKey } from "../../../../lib/text/log.ts";

/** How long a conversation goes without a change before its comings and goings
 * stop folding into one notice. */
const PRESENCE_WINDOW_MS = 5000;
/** The longest one notice keeps folding, so steady churn still reaches the
 * newest lines of the log. */
const PRESENCE_MOMENT_MS = 30_000;

type Change = "join" | "offline" | "leave";
type MemberChanges = Map<
	string,
	{ readonly name: string; readonly first: Change; readonly last: Change; readonly wasOffline: boolean }
>;

/** A run of comings and goings in one conversation, and the notice that says
 * it. */
interface Moment {
	readonly id: number;
	readonly started: number;
	/** When its latest change happened. */
	readonly latest: number;
	readonly hasDetails: boolean;
	readonly replayed: boolean;
	/** Each member's first and latest change in this moment, in the order they
	 * first changed. */
	readonly members: MemberChanges;
}
export class PresenceNarration {
	readonly #narrating = new Map<string, Moment>();
	constructor(
		readonly maxConversations: number,
		readonly windowMs = PRESENCE_WINDOW_MS,
		readonly momentMs = PRESENCE_MOMENT_MS,
	) {}

	clear(): void {
		this.#narrating.clear();
	}

	forget(conversation: string): void {
		this.#narrating.delete(conversation);
	}

	/** `now` is when the event happened, in milliseconds. Live and replayed
	 * activity use the same clock for the pause and duration boundaries. */
	present(
		conversation: string,
		presence: Presence | undefined,
		text: string,
		now: number,
		append: (notice: PresenceDescription) => number,
		update: (id: number, notice: PresenceDescription) => boolean,
		replayed = false,
		wasOffline = false,
	): void {
		const changes: [string, Change][] = presence?.kind === "join" || presence?.kind === "leave"
			? [[presence.name, presence.kind]]
			: presence?.kind === "offline"
			? presence.names.map((name) => [name, "offline"])
			: [];
		if (changes.length === 0) {
			this.forget(conversation);
			append({ text });
			return;
		}
		const prior = this.#narrating.get(conversation);
		this.#narrating.delete(conversation);
		if (
			prior != null && prior.replayed === replayed && now >= prior.latest && now - prior.latest < this.windowMs &&
			now - prior.started < this.momentMs && dayKey(now) === dayKey(prior.started)
		) {
			record(prior.members, changes, wasOffline);
			if (prior.members.size <= MAX_ROSTER_SEEN) {
				const description = describe(prior.members, prior.hasDetails);
				if (update(prior.id, description)) {
					this.#narrating.set(conversation, {
						...prior,
						latest: now,
						hasDetails: description.details != null,
					});
					return;
				}
			}
		}
		const members: MemberChanges = new Map();
		record(members, changes, wasOffline);
		const description = describe(members);
		const id = append(description);
		if (this.#narrating.size >= this.maxConversations) {
			const oldest = this.#narrating.keys().next().value;
			if (oldest != null) this.#narrating.delete(oldest);
		}
		this.#narrating.set(conversation, {
			id,
			started: now,
			latest: now,
			hasDetails: description.details != null,
			replayed,
			members,
		});
	}
}

function record(members: MemberChanges, changes: readonly [string, Change][], wasOffline: boolean): void {
	for (const [name, change] of changes) {
		const key = name.toLowerCase();
		const previous = members.get(key);
		members.set(key, {
			name,
			first: previous?.first ?? change,
			last: change,
			wasOffline: previous?.wasOffline ?? wasOffline,
		});
	}
}

function describe(members: MemberChanges, keepDetails = false): PresenceDescription {
	return describePresence(
		[...members.values()].map(({ name, first, last, wasOffline }) => [name, outcome(first, last, wasOffline)]),
		keepDetails,
	);
}

/** What a member's changes within one moment come to for a reader. */
function outcome(first: Change, last: Change, wasOffline: boolean): PresenceOutcome {
	if (first === "join") {
		if (last !== "join") return "passed";
		return wasOffline ? "online" : "joined";
	}
	return last === "join" ? "online" : last === "offline" ? "offline" : "left";
}
