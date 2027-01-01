// The directory is remote. Only a complete report describes a saved target.
import type { Approval } from "../../state/operations/deployment.ts";
export const states = {
	failed: "blocked",
	unknown: "unknown",
	working: "reconciling",
	waiting: "waiting",
	unchecked: "unchecked",
	pending: "modified",
	current: "reconciled",
} as const;
type Condition = {
	managed?: boolean;
	access?: string;
	status: keyof typeof states;
	messages: string[];
	needs: string[];
	rooms: string[];
};
export type Conditions = Record<string, Condition>;
type Rule = { kind: "session" } | { kind: "bot"; project?: string; harness?: string };
type Selector = string | Rule;
function selector(value: unknown): value is Selector {
	if (text(value)) return true;
	if (!object(value)) return false;
	if (value.kind === "session") return Object.keys(value).length === 1;
	return value.kind === "bot" && Object.keys(value).every((k) => ["kind", "project", "harness"].includes(k)) &&
		Object.values(value).every((v) => text(v) && v.length > 0) &&
		(value.harness === undefined || value.harness === "pi" || value.harness === "claude" ||
			value.harness === "codex");
}
type Room = { manager: string; admit?: string[]; name: string; policy: string; members: Selector[] | "all" };
export type Target = {
	owner: string;
	operations: { session: string; capability: string }[];
	bots: Record<
		string,
		{ state: "stopped" | "removed" } | {
			state: "running";
			nickname?: string;
			model?: string;
			effort?: string;
			harness: string;
			permission: string;
			project: string | null;
			operators: string[];
		}
	>;
	rooms: Room[];
};

export const REVIEW_FORMAT = "rooms.review.v2";
export type Report = {
	format: typeof REVIEW_FORMAT;
	generation?: string;
	conditions: Conditions;
	offers: Record<string, true>;
	active: Approval | null;
	receipts?: (Approval & { verified: boolean; withdrawn?: boolean; reason?: string | null })[];
	revision: string;
	updated: number;
	summary: string;
	target: Target | null;
};
const object = (value: unknown): value is Record<string, unknown> => value != null && typeof value === "object";
const text = (value: unknown): value is string => typeof value === "string";
const names = (value: unknown, max = 64): value is string[] =>
	Array.isArray(value) && value.length <= max && value.every(text);
function target(value: unknown): value is Target {
	return object(value) && text(value.owner) && Array.isArray(value.operations) &&
		value.operations.length <= 256 &&
		value.operations.every((op) => object(op) && text(op.session) && text(op.capability)) && object(value.bots) &&
		!Array.isArray(value.bots) && !Object.hasOwn(value.bots, "@shared") &&
		Object.keys(value.bots).length <= 64 &&
		Object.values(value.bots).every((b) =>
			object(b) &&
			(b.state === "stopped" || b.state === "removed" ||
				b.state === "running" && (b.nickname === undefined || text(b.nickname)) && text(b.harness) &&
					(b.model === undefined || text(b.model)) && (b.effort === undefined || text(b.effort)) &&
					names(b.operators, 65) && text(b.permission) && (b.project === null || text(b.project)))
		) && Array.isArray(value.rooms) &&
		value.rooms.length <= 64 &&
		value.rooms.every((r) =>
			object(r) && text(r.manager) && text(r.name) && text(r.policy) &&
			(r.admit === undefined || names(r.admit)) &&
			(r.members === "all" || Array.isArray(r.members) && r.members.length <= 128 && r.members.every(selector))
		);
}
/** A report read from the directory: `null` when no controller publishes one, `undefined` when it is malformed. */
export function parseReport(value: unknown): Report | null | undefined {
	if (value === null) return null;
	return complete(value) ? value : undefined;
}
function approval(value: unknown): value is Approval & Record<string, unknown> {
	return object(value) && text(value.request) && /^[0-9a-f]{32}$/.test(value.request) && text(value.node) &&
		value.node.length > 0;
}
function isConditions(rows: unknown): rows is Conditions {
	return object(rows) && !Array.isArray(rows) &&
		Object.values(rows).every((c) =>
			object(c) &&
			(c.managed === undefined || typeof c.managed === "boolean") &&
			(c.access === undefined || text(c.access)) && text(c.status) &&
			Object.hasOwn(states, c.status) && names(c.messages, 80) && names(c.rooms) && names(c.needs, 65) &&
			(c.status !== "pending" || c.needs.length === 0)
		);
}
export function membership(room: Room) {
	const selectors: Selector[] = room.members === "all" ? [{ kind: "bot" }] : room.members;
	return { named: selectors.filter(text), rules: selectors.filter((entry) => typeof entry !== "string") };
}
export function sessions(target: Target) {
	return ["@shared", ...Object.keys(target.bots).filter((key) => target.bots[key].state === "running")];
}
function matches(rule: Rule, bot: Target["bots"][string] | undefined): boolean {
	if (rule.kind === "session") return true;
	return bot?.state === "running" && (rule.project === undefined || rule.project === bot.project) &&
		(rule.harness === undefined || rule.harness === bot.harness);
}
// Cross-check the controller's seat rows against the profiles in this review.
// A missing or extra seat invalidates the review. Only the controller offers changes.
function completeMembership(target: Target, conditions: Conditions): boolean {
	const eligible = sessions(target);
	const seats = new Set(Object.keys(conditions).filter((key) => key.startsWith("seat/")));
	for (const room of target.rooms) {
		if (!conditions["room/" + room.name] || !eligible.includes(room.manager)) return false;
		const { named, rules } = membership(room);
		if (named.some((key) => key === room.manager || !eligible.includes(key))) return false;
		for (const key of eligible) {
			if (key === room.manager) continue;
			if (!named.includes(key) && !rules.some((rule) => matches(rule, target.bots[key]))) continue;
			const step = `seat/${key}/${room.name}`;
			if (!conditions[step]?.access || !seats.delete(step)) return false;
		}
	}
	return seats.size === 0;
}
function complete(value: unknown): value is Report {
	if (
		!object(value) || value.format !== REVIEW_FORMAT || Object.hasOwn(value, "admissionDirectories") ||
		!text(value.revision) || !/^[0-9a-f]{32}$/.test(value.revision) ||
		typeof value.updated !== "number" || !Number.isSafeInteger(value.updated) || value.updated < 0 ||
		Number.isNaN(new Date(value.updated).valueOf()) || !text(value.summary) ||
		!(value.target === null || target(value.target)) ||
		!object(value.offers) || Array.isArray(value.offers) ||
		!Object.entries(value.offers).every(([key, offered]) =>
			value.target !== null && offered === true && !key.startsWith("remove/") && !key.startsWith("stop/") &&
			key !== "removed" && key !== "stopped"
		) ||
		(value.active !== null && (!approval(value.active) || Object.keys(value.offers).length !== 0)) ||
		!isConditions(value.conditions)
	) return false;
	if (
		value.receipts !== undefined &&
		(!Array.isArray(value.receipts) || value.receipts.length > 8 ||
			!value.receipts.every((ack) =>
				approval(ack) && typeof ack.verified === "boolean" &&
				(ack.withdrawn === undefined || typeof ack.withdrawn === "boolean") &&
				(ack.reason == null || text(ack.reason))
			))
	) return false;
	if (value.target !== null) {
		if (!text(value.generation) || !/^[a-f0-9]{64}$/.test(value.generation)) return false;
		const { conditions, target } = value;
		if (
			!conditions.owner ||
			!target.operations.every((op) => conditions[`operation/${op.session}/${op.capability}`]?.access) ||
			!completeMembership(target, conditions) ||
			!Object.entries(target.bots).every(([name, bot]) =>
				bot.state !== "running" ||
				conditions["session/" + name] && conditions["bot/" + name] &&
					bot.operators.every((session) => conditions[`control/${name}/${session}`]?.access)
			)
		) return false;
	}
	return true;
}
