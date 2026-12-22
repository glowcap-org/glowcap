import { deployment as copy } from "../../../lib/text/deployment.ts";
// The directory is remote. Only a complete report describes a saved target.
const states = {
	failed: "blocked",
	unknown: "blocked",
	working: "reconciling",
	unchecked: "unchecked",
	pending: "modified",
	current: "reconciled",
} as const;
type Condition = { access?: string; status: keyof typeof states; messages: string[]; needs: string[]; rooms: string[] };
type Conditions = Record<string, Condition>;
type Room = { manager: string; admit?: string[]; name: string; policy: string; members: string[] | "all" };
type Target = {
	owner: string;
	operations: { session: string; capability: string }[];
	bots: Record<
		string,
		{ state: "stopped" } | {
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
type Approval = { request: string; node: string };
export type Report = {
	generation?: string;
	conditions: Conditions;
	offers: Record<string, true>;
	active: Approval | null;
	receipts?: (Approval & { verified: boolean; reason?: string | null })[];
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
		!Array.isArray(value.bots) &&
		Object.keys(value.bots).length <= 64 &&
		Object.values(value.bots).every((b) =>
			object(b) &&
			(b.state === "stopped" ||
				b.state === "running" && (b.nickname === undefined || text(b.nickname)) && text(b.harness) &&
					(b.model === undefined || text(b.model)) && (b.effort === undefined || text(b.effort)) &&
					names(b.operators, 65) && text(b.permission) && (b.project === null || text(b.project)))
		) && Array.isArray(value.rooms) &&
		value.rooms.length <= 64 &&
		value.rooms.every((r) =>
			object(r) && text(r.manager) && text(r.name) && text(r.policy) &&
			(r.admit === undefined || names(r.admit)) &&
			(r.members === "all" || names(r.members))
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
			object(c) && (c.access === undefined || text(c.access)) && text(c.status) &&
			Object.hasOwn(states, c.status) && names(c.messages, 80) && names(c.rooms) && names(c.needs, 65)
		);
}
function complete(value: unknown): value is Report {
	if (
		!object(value) || !text(value.revision) || !/^[0-9a-f]{32}$/.test(value.revision) ||
		!Number.isSafeInteger(value.updated) || !text(value.summary) ||
		!(value.target === null || target(value.target)) ||
		!object(value.offers) || Array.isArray(value.offers) || !Object.values(value.offers).every((v) => v === true) ||
		(value.active !== null && (!approval(value.active) || Object.keys(value.offers).length !== 0)) ||
		!isConditions(value.conditions)
	) return false;
	if (
		value.receipts !== undefined &&
		(!Array.isArray(value.receipts) || value.receipts.length > 8 ||
			!value.receipts.every((ack) =>
				approval(ack) && typeof ack.verified === "boolean" &&
				(ack.reason == null || text(ack.reason))
			))
	) return false;
	if (value.target !== null) {
		if (!text(value.generation) || !/^[a-f0-9]{64}$/.test(value.generation)) return false;
		const { conditions, target } = value;
		const running = Object.keys(target.bots).filter((key) => target.bots[key].state === "running");
		if (
			!conditions.owner ||
			!target.operations.every((op) => conditions[`operation/${op.session}/${op.capability}`]?.access) ||
			!target.rooms.every((r) =>
				conditions["room/" + r.name] &&
				(r.members === "all" ? running : r.members).every((key) =>
					key === r.manager || conditions[`seat/${key}/${r.name}`]?.access
				)
			) ||
			!Object.entries(target.bots).every(([name, bot]) =>
				bot.state === "stopped" ||
				conditions["session/" + name] && conditions["bot/" + name] &&
					bot.operators.every((session) => conditions[`control/${name}/${session}`]?.access)
			)
		) return false;
	}
	return true;
}

function groups(cfg: Target, conditions: Conditions, label: (key: string) => string) {
	return [
		{
			key: "shared",
			title: copy.shared,
			rows: [{
				key: "owner",
				title: cfg.owner,
				detail: copy.session,
			}],
		},
		{
			key: "sessions",
			title: copy.sessions,
			rows: Object.keys(cfg.bots).flatMap((name) => {
				const key = "session/" + name;
				const check = conditions[key];
				if (!check || (check.status === "current" && !check.needs.length)) return [];
				return [{ key, title: copy.botSession(label(name)), detail: copy.prepare }];
			}),
		},
		{
			key: "rooms",
			title: copy.rooms,
			rows: cfg.rooms.map((r) => ({
				key: "room/" + r.name,
				title: "#" + r.name,
				detail: [
					r.policy,
					copy.managed + label(r.manager),
					...(r.members === "all" ? [copy.all] : r.members.map(label)),
					...(r.admit ? [copy.admission(r.admit.map(label))] : []),
				].join(", "),
			})),
		},
		{
			key: "bots",
			title: copy.bots,
			rows: Object.entries(cfg.bots).flatMap(([name, bot]) => {
				if (bot.state === "stopped") return [];
				const seats = conditions["bot/" + name].rooms.map((room) => "#" + room);
				return {
					key: "bot/" + name,
					title: label(name),
					detail: [
						copy.agent(bot.harness, bot.permission),
						...(bot.model ? [copy.model(bot.model)] : []),
						...(bot.effort ? [copy.effort(bot.effort)] : []),
						...(bot.project ? [copy.project(bot.project)] : []),
						...bot.operators.map((key) => copy.operated + label(key)),
						...(bot.nickname ? [copy.key + name] : []),
						...(seats.length ? seats : [copy.dm]),
					].join(", "),
				};
			}),
		},
		{
			key: "access",
			title: copy.access,
			rows: Object.entries(conditions).flatMap(([key, row]) =>
				!key.startsWith("seat/") && row.access ? [{ key, title: row.access, detail: key }] : []
			),
		},
		{
			key: "memberships",
			title: copy.memberships,
			rows: Object.entries(conditions).flatMap(([key, row]) =>
				key.startsWith("seat/") && row.access ? [{ key, title: row.access, detail: key }] : []
			),
		},
		{
			key: "stopped",
			title: copy.stopped,
			rows: Object.keys(cfg.bots).filter((k) => cfg.bots[k].state === "stopped").map((name) => ({
				key: "stop/" + name,
				title: name,
				detail: copy.stop,
			})),
		},
	].filter((group) => group.rows.length);
}
export function branches(cfg: Target, conditions: Conditions) {
	const label = (key: string) => {
		if (key === "@shared") return cfg.owner;
		const bot = cfg.bots[key];
		return bot?.state === "running" ? bot.nickname ?? key : key;
	};
	const need = (key: string) => {
		if (key === "owner") return cfg.owner;
		if (key.startsWith("session/")) return copy.botSession(label(key.slice(8)));
		if (key.startsWith("bot/")) return label(key.slice(4));
		return resource(key);
	};
	return groups(cfg, conditions, label).map((group) => {
		const rows = group.rows.map((row) => {
			const check = conditions[row.key];
			return {
				...row,
				state: states[check?.status ?? "unchecked"],
				messages: check?.messages ?? [],
				needs: check?.needs.map(need) ?? [],
			};
		});
		const state = Object.values(states).find((key) => rows.some((row) => row.state === key)) ?? "unchecked";
		const changes = rows.filter((row) => row.state === "modified");
		return { ...group, rows, state, changes };
	});
}
export function resource(key: string) {
	if (key === "deployment") return copy.title;
	if (key === "owner") return copy.shared;
	if (key === "rooms") return copy.rooms;
	if (key === "bots") return copy.bots;
	if (key === "access") return copy.access;
	if (key === "memberships") return copy.memberships;
	if (key.startsWith("session/")) return copy.botSession(key.slice(8));
	if (key.startsWith("room/")) return "#" + key.slice(5);
	return key.replace(/^bot\//, "");
}
type Pending = Approval & { withdrawing?: boolean };
export type Interaction = string | { review: Approval } | Pending;
export const reportLifetime = 90_000;
export function fresh(report: Report, now: number) {
	return Math.abs(now - report.updated) < reportLifetime;
}

/** A review belongs to a single uninterrupted offer. A submitted request
 * survives a disconnect until the controller reports its outcome. */
export function advance(current: Interaction, report: Report | null | undefined, stale: boolean): Interaction {
	if (typeof current === "string") return current;
	if ("review" in current) {
		const { request, node } = current.review;
		return !stale && report?.revision === request && report.offers[node] ? current : copy.expired;
	}
	if (report === undefined) return current;
	return report === null ? copy.unconfirmed : receipt(current, report) ?? current;
}

export function receipt(pending: Pending, report: Report) {
	const matches = (item: Approval) => item.request === pending.request && item.node === pending.node;
	const ack = report.receipts?.find(matches);
	if (ack) return ack.verified ? copy.verified : ack.reason || copy.unconfirmed;
	if (report.revision === pending.request || (report.active && matches(report.active))) return;
	return copy.unconfirmed;
}
