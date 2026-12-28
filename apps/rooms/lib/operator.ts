// The client side of the Rooms operator capability.

import type { Ref, Session } from "@glowcap/runtime";
import { ask } from "./ask.ts";
import { takeOperationsCap } from "./operations.ts";
import { MAX_OPERATOR_PAGE, MAX_OPERATOR_QUERY, MAX_OPERATOR_RETIRE_BATCH } from "./limits.ts";
import {
	GIVE_MANAGER,
	GIVE_STEWARD,
	OPERATOR_CHANGED_SINCE,
	OPERATOR_RETIRE_MATCHING,
	OPERATOR_SNAPSHOT,
	REVOKE_STEWARD,
} from "./protocol_operator.ts";
import {
	isOperatorCategory,
	OPERATOR_CATEGORIES,
	type OperatorCategory,
	type OperatorReferenceKind,
} from "./operator_vocabulary.ts";
export {
	clearOperatorTrouble,
	disconnectSession,
	releaseOperatorReference,
	removeOperatorRoom,
	resetOperatorScope,
	revokeNick,
	revokeRoomAuthority,
	revokeRoomLink,
} from "./operator_mutations.ts";

export { type OperatorCategory, type OperatorReferenceKind, type OperatorResetScope } from "./operator_vocabulary.ts";

export {
	type OperatorLinkRow,
	type OperatorPage,
	operatorPageAnswer,
	type OperatorReferenceRow,
	type OperatorRegistrationRow,
	type OperatorRoomKind,
	type OperatorRoomRow,
	type OperatorSessionRow,
	type OperatorTroubleRow,
	parseOperatorPageAnswer,
	type StewardshipRow,
} from "./operator_rows.ts";
import {
	type OperatorPage,
	type OperatorPageOf,
	parseOperatorPageAnswer,
	parseRow,
	type StewardshipRow,
} from "./operator_rows.ts";

export type { OperatorSnapshot } from "./operator_snapshot.ts";
import type { OperatorSnapshot } from "./operator_snapshot.ts";

export async function operatorPage<C extends OperatorCategory>(
	session: Session,
	cap: Ref,
	category: C,
	cursor = "",
	query = "",
	referenceKind: OperatorReferenceKind | null = null,
): Promise<OperatorPageOf<C>> {
	const raw = await ask(
		session,
		cap,
		OPERATOR_SNAPSHOT,
		[
			category,
			cursor,
			BigInt(MAX_OPERATOR_PAGE),
			query.slice(0, MAX_OPERATOR_QUERY),
			...(category === "references" && referenceKind !== null ? [referenceKind] : []),
		],
		"the Rooms operator did not answer",
	);
	return parseOperatorPageAnswer(category, raw);
}

/** The result of one bulk retire batch. `remaining` counts matching rows
 * that still offer a retire action. */
export interface OperatorRetireBatch {
	retired: number;
	remaining: number;
	/** The first row-level refusal this sweep met, or empty. */
	refused: string;
}

export async function operatorRetireMatching(
	session: Session,
	cap: Ref,
	category: OperatorCategory,
	query: string,
	limit = MAX_OPERATOR_RETIRE_BATCH,
	referenceKind: OperatorReferenceKind | null = null,
): Promise<OperatorRetireBatch> {
	const raw = await ask(
		session,
		cap,
		OPERATOR_RETIRE_MATCHING,
		[
			category,
			query.slice(0, MAX_OPERATOR_QUERY),
			BigInt(Math.min(limit, MAX_OPERATOR_RETIRE_BATCH)),
			...(category === "references" && referenceKind !== null ? [referenceKind] : []),
		],
		"the Rooms operator did not answer",
	);
	return parseOperatorRetireAnswer(raw);
}

/** The answer a bulk retire gives, whether it came from the operator itself or
 * was relayed by a durable session. */
function parseOperatorRetireAnswer(raw: unknown): OperatorRetireBatch {
	if (
		!Array.isArray(raw) || raw.length !== 3 || typeof raw[0] !== "bigint" || typeof raw[1] !== "bigint" ||
		typeof raw[2] !== "string" || raw[0] < 0n || raw[1] < 0n
	) throw new Error("the Rooms operator answered an invalid retire batch");
	return { retired: Number(raw[0]), remaining: Number(raw[1]), refused: raw[2] };
}

export async function snapshotOperator(
	session: Session,
	cap: Ref,
	query = "",
	referenceKind: OperatorReferenceKind | null = null,
): Promise<OperatorSnapshot> {
	const raw = await ask(
		session,
		cap,
		OPERATOR_SNAPSHOT,
		referenceKind === null ? (query === "" ? [] : [query.slice(0, MAX_OPERATOR_QUERY)]) : [
			query.slice(0, MAX_OPERATOR_QUERY),
			referenceKind,
		],
		"the Rooms operator did not answer",
	);
	if (
		!Array.isArray(raw) || raw.length !== 2 || typeof raw[0] !== "bigint" || raw[0] < 0n ||
		!Array.isArray(raw[1]) || raw[1].length !== OPERATOR_CATEGORIES.length
	) {
		throw new Error("the Rooms operator answered an invalid snapshot");
	}
	const revision = raw[0];
	const answers = new Map<OperatorCategory, unknown[]>();
	for (const rawPage of raw[1]) {
		if (!Array.isArray(rawPage) || rawPage.length !== 4 || !isOperatorCategory(rawPage[0])) {
			throw new Error("the Rooms operator answered an invalid snapshot category");
		}
		const category = rawPage[0];
		if (answers.has(category)) throw new Error("the Rooms operator repeated a snapshot category");
		answers.set(category, [revision, rawPage[1], rawPage[2], rawPage[3]]);
	}
	if (answers.size !== OPERATOR_CATEGORIES.length) {
		throw new Error("the Rooms operator omitted a snapshot category");
	}
	const page = <C extends OperatorCategory>(category: C): OperatorPageOf<C> => {
		const answer = answers.get(category);
		if (answer == null) throw new Error(`the Rooms operator omitted the ${category} snapshot`);
		return parseOperatorPageAnswer(category, answer);
	};
	const pages = {
		stewardships: page("stewardships"),
		links: page("links"),
		registrations: page("registrations"),
		sessions: page("sessions"),
		rooms: page("rooms"),
		references: page("references"),
		trouble: page("trouble"),
	} satisfies Record<OperatorCategory, OperatorPage>;
	const each = <T>(read: (page: OperatorPage) => T): Record<OperatorCategory, T> => ({
		stewardships: read(pages.stewardships),
		links: read(pages.links),
		registrations: read(pages.registrations),
		sessions: read(pages.sessions),
		rooms: read(pages.rooms),
		references: read(pages.references),
		trouble: read(pages.trouble),
	});
	return {
		revision,
		stewardships: pages.stewardships.rows,
		links: pages.links.rows,
		registrations: pages.registrations.rows,
		sessions: pages.sessions.rows,
		rooms: pages.rooms.rows,
		references: pages.references.rows,
		trouble: pages.trouble.rows,
		next: each((page) => page.next),
		totals: each((page) => page.total),
	};
}

/** The revision the operator's lists moved to past `since`, or null when
 * they stood for as long as the operator holds an ask. A holder follows the
 * lists by reading them and asking again from the revision that read shows. */
export async function operatorChangedSince(session: Session, cap: Ref, since: bigint): Promise<bigint | null> {
	const raw = await ask(
		session,
		cap,
		OPERATOR_CHANGED_SINCE,
		[since],
		"the Rooms operator did not say whether its lists moved",
	);
	return parseChangedSinceAnswer(raw);
}

/** The revision an operator answered its lists moved to, or null for lists
 * that stood. */
export function parseChangedSinceAnswer(raw: unknown): bigint | null {
	if (raw === null) return null;
	if (typeof raw !== "bigint" || raw < 0n) {
		throw new Error("the Rooms operator answered an invalid revision");
	}
	return raw;
}

/** Fetch the operator capability and take its first inventory. */
export async function takeRoomsOperator(session: Session, pasted: string): Promise<{
	cap: Ref;
	snapshot: OperatorSnapshot;
}> {
	const { cap, taken } = await takeOperationsCap(session, pasted, (fetched) => snapshotOperator(session, fetched));
	return { cap, snapshot: taken };
}

export async function giveStewardship(session: Session, cap: Ref, name: string): Promise<StewardshipRow> {
	const row = parseRow(
		await ask(session, cap, GIVE_STEWARD, [name], `the Rooms operator did not give stewardship for "${name}"`),
	);
	if (row === null) throw new Error("the Rooms operator answered give without a stewardship row");
	return row;
}

export async function giveRoomManager(session: Session, cap: Ref, roomIdentity: string): Promise<string> {
	const answer = await ask(
		session,
		cap,
		GIVE_MANAGER,
		[roomIdentity],
		"the Rooms operator did not give room management",
	);
	if (typeof answer !== "string" || answer === "") {
		throw new Error("the Rooms operator answered no manager sturdyref");
	}
	return answer;
}

export async function revokeStewardship(session: Session, cap: Ref, name: string): Promise<StewardshipRow> {
	const row = parseRow(
		await ask(
			session,
			cap,
			REVOKE_STEWARD,
			[name],
			`the Rooms operator did not revoke stewardship for "${name}"`,
		),
	);
	if (row === null) throw new Error("the Rooms operator answered revoke without a stewardship row");
	return row;
}
