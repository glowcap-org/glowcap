import { deployment as copy } from "../../../lib/text/deployment.ts";
// The directory is remote. Only a complete report describes a saved target.
export type Condition = { status: "current" | "working" | "pending" | "unknown" | "failed"; messages: string[] };
type Conditions = Record<string, Condition>;
type Dependencies = Record<string, string[]>;
type Room = { admit?: string[]; name: string; policy: string; members: string[] | "all" };
type Target = {
	owner: string;
	operations: boolean;
	operate_bots: boolean;
	bots: Record<
		string,
		{ state: "stopped" } | {
			state: "running";
			nickname?: string;
			harness: string;
			permission: string;
			project: string | null;
		}
	>;
	rooms: Room[];
};
type Approval = { request: string; node: string };
export type Report = {
	generation?: string;
	dependencies?: Dependencies;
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
const names = (value: unknown): value is string[] => Array.isArray(value) && value.length <= 64 && value.every(text);
function target(value: unknown): value is Target {
	return object(value) && text(value.owner) && typeof value.operations === "boolean" &&
		typeof value.operate_bots === "boolean" && object(value.bots) && !Array.isArray(value.bots) &&
		Object.keys(value.bots).length <= 64 &&
		Object.values(value.bots).every((b) =>
			object(b) &&
			(b.state === "stopped" ||
				b.state === "running" && (b.nickname === undefined || text(b.nickname)) && text(b.harness) &&
					text(b.permission) && (b.project === null || text(b.project)))
		) && Array.isArray(value.rooms) &&
		value.rooms.length <= 64 &&
		value.rooms.every((r) =>
			object(r) && text(r.name) && text(r.policy) && (r.admit === undefined || names(r.admit)) &&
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
function complete(value: unknown): value is Report {
	if (
		!object(value) || !text(value.revision) || !/^[0-9a-f]{32}$/.test(value.revision) ||
		!Number.isSafeInteger(value.updated) || !text(value.summary) ||
		!(value.target === null || target(value.target)) ||
		!object(value.offers) || Array.isArray(value.offers) || !Object.values(value.offers).every((v) => v === true) ||
		(value.active !== null && (!approval(value.active) || Object.keys(value.offers).length !== 0)) ||
		!object(value.conditions) || Array.isArray(value.conditions) ||
		!Object.values(value.conditions).every((c) =>
			object(c) && text(c.status) && ["current", "working", "pending", "unknown", "failed"].includes(c.status) &&
			names(c.messages)
		)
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
		if (!text(value.generation) || !/^[a-f0-9]{64}$/.test(value.generation) || !object(value.dependencies)) {
			return false;
		}
		const edges = value.dependencies;
		const resources = new Set([
			"owner",
			...value.target.rooms.map((r) => "room/" + r.name),
			...Object.entries(value.target.bots).flatMap(([n, b]) => b.state === "running" ? ["bot/" + n] : []),
		]);
		for (const key of resources) {
			const deps = edges[key];
			if (!Array.isArray(deps) || deps.length > 65 || !deps.every((d) => text(d) && resources.has(d))) {
				return false;
			}
		}
	}
	return true;
}

export function groups(cfg: Target, dependencies: Dependencies) {
	const label = (key: string) => {
		const bot = cfg.bots[key];
		return bot?.state === "running" ? bot.nickname ?? key : key;
	};
	return [
		{
			key: "shared",
			title: copy.shared,
			rows: [{
				key: "owner",
				requires: dependencies.owner,
				title: cfg.owner,
				detail: cfg.operations ? copy.operations : copy.manager,
			}],
		},
		{
			key: "rooms",
			title: copy.rooms,
			rows: cfg.rooms.map((r) => ({
				key: "room/" + r.name,
				requires: dependencies["room/" + r.name],
				title: "#" + r.name,
				detail: [
					r.policy,
					copy.managed + cfg.owner,
					...(r.members === "all" ? [copy.all] : r.members.map(label)),
					...(r.admit ? [copy.admission(r.admit.map(label))] : []),
				].join(
					", ",
				),
			})),
		},
		{
			key: "bots",
			title: copy.bots,
			rows: Object.entries(cfg.bots).flatMap(([name, bot]) => {
				if (bot.state === "stopped") return [];
				const requires = dependencies["bot/" + name];
				const seats = requires.filter((key) => key.startsWith("room/")).map(resource);
				return {
					key: "bot/" + name,
					requires,
					title: label(name),
					detail: [
						copy.agent(bot.harness, bot.permission),
						...(bot.project ? [copy.project(bot.project)] : []),
						cfg.operate_bots ? copy.operated + cfg.owner : copy.unmanagedControl,
						...(bot.nickname ? [copy.key + name] : []),
						...(seats.length ? seats : [copy.dm]),
					].join(", "),
				};
			}),
		},
		{
			key: "stopped",
			title: copy.stopped,
			rows: Object.keys(cfg.bots).filter((k) => cfg.bots[k].state === "stopped").map((name) => ({
				key: "stop/" + name,
				requires: [] as string[],
				title: name,
				detail: copy.stop,
			})),
		},
	].filter((group) => group.rows.length);
}
export function describe(items: Condition[]) {
	const states = new Set(items.map((c) => c.status));
	const state = states.has("failed") || states.has("unknown")
		? copy.states.blocked
		: states.has("working")
		? copy.states.reconciling
		: states.has("pending")
		? copy.states.modified
		: states.has("current")
		? copy.states.reconciled
		: copy.states.unchecked;
	return { state, messages: items.flatMap((c) => c.messages) };
}
export function branches(cfg: Target, conditions: Conditions, dependencies: Dependencies) {
	// A bot's check covers its session, its required seats and its process.
	// A missing observation in a scoped report cannot stand in for a check.
	const tree = groups(cfg, dependencies).map((group) => ({
		...group,
		rows: group.rows.map((row) => {
			const items: Condition[] = [];
			let complete = true;
			function add(key: string, room?: string) {
				const condition = conditions[key];
				if (!condition) {
					complete = false;
					return;
				}
				items.push(
					room === undefined
						? condition
						: { ...condition, messages: condition.messages.map((message) => "#" + room + ": " + message) },
				);
			}
			if (row.key.startsWith("bot/")) {
				const bot = row.key.slice(4);
				add("session/" + bot);
				for (const key of row.requires) {
					if (!key.startsWith("room/")) continue;
					const room = key.slice(5);
					add("seat/" + bot + "/" + room, room);
				}
			}
			add(row.key);
			const summary = describe(items);
			if (!complete && summary.state !== copy.states.blocked && summary.state !== copy.states.reconciling) {
				summary.state = copy.states.unchecked;
			}
			return { ...row, ...summary };
		}),
	}));
	const nodes = new Map(tree.flatMap((g) => g.rows.map((row) => [row.key, row] as const)));
	return tree.map((group) => {
		// A requirement the plan has no row for still blocks the repair.
		const rows = group.rows.map((row) => ({
			...row,
			needs: row.requires
				.filter((key) => nodes.get(key)?.state !== copy.states.reconciled)
				.map((key) => nodes.get(key)?.title ?? resource(key)),
		}));
		const states = new Set(rows.map((row) => row.state));
		const state = [
			copy.states.blocked,
			copy.states.reconciling,
			copy.states.unchecked,
			copy.states.modified,
			copy.states.reconciled,
		].find((label) => states.has(label));
		const changes = rows.filter((row) => row.state === copy.states.modified);
		const repair = (group.key === "rooms" || group.key === "bots") &&
			rows.every((r) =>
				!r.needs.length && (r.state === copy.states.reconciled || r.state === copy.states.modified)
			) &&
			changes.length > 1;
		return { ...group, rows, state, changes, repair };
	});
}
export function resource(key: string) {
	if (key === "deployment") return copy.title;
	if (key === "owner") return copy.shared;
	if (key === "rooms") return copy.rooms;
	if (key === "bots") return copy.bots;
	if (key.startsWith("room/")) return "#" + key.slice(5);
	return key.replace(/^bot\//, "");
}
export type Pending = Approval & { withdrawing?: boolean };
export function receipt(pending: Pending, report: Report) {
	const matches = (item: Approval) => item.request === pending.request && item.node === pending.node;
	const ack = report.receipts?.find(matches);
	if (ack) return ack.verified ? copy.verified : ack.reason || copy.unconfirmed;
	if (report.revision === pending.request || (report.active && matches(report.active))) return;
	return copy.unconfirmed;
}
