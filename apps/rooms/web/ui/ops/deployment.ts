import { deployment as copy } from "../../../lib/text/deployment.ts";
// The directory is remote. Only a complete report describes a saved target.
export type Step = { target: string; phase: string; status: string; message: string };
type Room = { name: string; policy: string; members: string[] | "all" };
type Target = {
	owner: string;
	operations: boolean;
	operate_bots: boolean;
	bots: Record<string, { harness: string; permission: string; project: string | null }>;
	rooms: Room[];
	retire: string[];
	rename: { from: string; to: string }[];
};
export type Report = {
	last?: { request: string; node: string; updated: number; ok: boolean; message: string };
	revision: string;
	updated: number;
	accepting: boolean;
	summary: string;
	steps: Step[];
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
			object(b) && text(b.harness) && text(b.permission) && (b.project === null || text(b.project))
		) &&
		names(value.retire) && Array.isArray(value.rename) &&
		value.rename.every((r) => object(r) && text(r.from) && text(r.to)) && Array.isArray(value.rooms) &&
		value.rooms.length <= 64 &&
		value.rooms.every((r) =>
			object(r) && text(r.name) && text(r.policy) && (r.members === "all" || names(r.members))
		);
}
export function parseReport(value: unknown): Report | null | undefined {
	if (value === null) return null;
	if (object(value) && value.last !== undefined) {
		const { last } = value;
		if (
			!object(last) || !text(last.request) || !text(last.node) || !Number.isSafeInteger(last.updated) ||
			typeof last.ok !== "boolean" ||
			!text(last.message)
		) return undefined;
	}
	if (
		!object(value) || !text(value.revision) || !/^[0-9a-f]{32}$/.test(value.revision) ||
		!Number.isSafeInteger(value.updated) || typeof value.accepting !== "boolean" || !text(value.summary) ||
		!(value.target === null || target(value.target)) || !Array.isArray(value.steps) ||
		!value.steps.every((s) => object(s) && [s.target, s.phase, s.status, s.message].every(text))
	) return undefined;
	return value as Report;
}

export function groups(cfg: Target) {
	return [
		{
			key: "shared",
			title: copy.shared,
			rows: [{
				key: "owner",
				requires: [] as string[],
				title: cfg.owner,
				detail: cfg.operations ? copy.operations : copy.manager,
			}],
		},
		{
			key: "rooms",
			title: copy.rooms,
			rows: cfg.rooms.map((r) => ({
				key: "room/" + r.name,
				requires: ["owner"],
				title: "#" + r.name,
				detail: [r.policy, copy.managed + cfg.owner, ...(r.members === "all" ? [copy.all] : r.members)].join(
					", ",
				),
			})),
		},
		{
			key: "bots",
			title: copy.bots,
			rows: Object.entries(cfg.bots).map(([name, bot]) => {
				const previous = cfg.rename.find((r) => r.to === name)?.from;
				const seats = cfg.rooms.filter((r) => r.members === "all" || r.members.includes(name));
				return {
					key: "bot/" + name,
					requires: ["owner", ...seats.map((r) => "room/" + r.name)],
					title: name,
					detail: [
						copy.agent(bot.harness, bot.permission),
						...(bot.project ? [copy.project(bot.project)] : []),
						...(cfg.operate_bots ? [copy.operated + cfg.owner] : []),
						...(previous ? [copy.rename + previous] : []),
						...(seats.length ? seats.map((r) => "#" + r.name) : [copy.dm]),
					].join(", "),
				};
			}),
		},
		{
			key: "retired",
			title: copy.retired,
			rows: cfg.retire.map((name) => ({
				key: "retire/" + name,
				requires: [] as string[],
				title: name,
				detail: copy.stop,
			})),
		},
	].filter((group) => group.rows.length);
}
export function describe(steps: Step[]) {
	const phase = steps.at(-1)?.phase;
	const current = steps.filter((s) => s.phase === phase);
	const messages = current.filter((s) => !["checking", "current", "ready", "reconciling"].includes(s.status));
	const state = current.some((s) => ["skipped", "blocked", "unconfirmed"].includes(s.status))
		? copy.states.blocked
		: current.some((s) => ["planned", "drift"].includes(s.status))
		? copy.states.modified
		: phase === "apply"
		? copy.states.reconciling
		: current.some((s) => ["current", "ready"].includes(s.status))
		? copy.states.reconciled
		: phase
		? copy.states.checking
		: copy.states.unchecked;
	return { state, messages };
}

export function branches(cfg: Target, steps: Step[]) {
	const byTarget = new Map<string, Step[]>();
	for (const step of steps) {
		const list = byTarget.get(step.target);
		if (list) list.push(step);
		else byTarget.set(step.target, [step]);
	}
	const tree = groups(cfg);
	const nodes = new Map(
		tree.flatMap((g) =>
			g.rows.map((row) => [row.key, { ...row, ...describe(byTarget.get(row.key) ?? []) }] as const)
		),
	);
	return tree.map((group) => {
		const rows = group.rows.map((row) => {
			const node = nodes.get(row.key)!;
			const needs = row.requires.map((key) => nodes.get(key)!).filter((dep) =>
				dep.state !== copy.states.reconciled
			);
			return { ...node, needs: needs.map((dep) => dep.title) };
		});
		const states = new Set(rows.map((row) => row.state));
		const state = [
			copy.states.blocked,
			copy.states.reconciling,
			copy.states.checking,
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
export type Pending = { revision: string; node?: string };
export function receipt(pending: Pending, report: Report) {
	if (report.revision === pending.revision || !report.accepting) return;
	if (!pending.node) return "";
	return report.last?.request === pending.revision && report.last.node === pending.node ? "" : copy.unconfirmed;
}
