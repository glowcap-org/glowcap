import { deployment as copy } from "../../../lib/text/deployment.ts";
// The directory is remote. Only a complete report describes a saved target.
export type Step = { target: string; phase: string; status: string; message: string };
type Dependencies = Record<string, string[]>;
type Room = { admit?: string[]; name: string; policy: string; members: string[] | "all" };
type Target = {
	owner: string;
	operations: boolean;
	operate_bots: boolean;
	bots: Record<string, { harness: string; permission: string; project: string | null }>;
	rooms: Room[];
	retire: string[];
	rename: { from: string; to: string }[];
};
type Execution = {
	id: string;
	request: string;
	node: string;
	state: keyof typeof copy.runs;
	updated: number;
	completed: string[];
	pending: string | null;
};
export type Report = {
	generation?: string;
	dependencies?: Dependencies;
	execution?: Execution | null;
	history?: Execution[];
	resume?: number[];
	pause?: boolean;
	cancel?: boolean;
	repair?: boolean;
	failure?: string;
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
			object(r) && text(r.name) && text(r.policy) && (r.admit === undefined || names(r.admit)) &&
			(r.members === "all" || names(r.members))
		);
}
function execution(run: unknown): run is Execution {
	return object(run) && text(run.id) && text(run.request) && text(run.node) && text(run.state) &&
		Object.hasOwn(copy.runs, run.state) && Number.isSafeInteger(run.updated) &&
		(run.pending === null || text(run.pending)) && Array.isArray(run.completed) && run.completed.length <= 129 &&
		run.completed.every(text);
}
export function waiting(report?: Report | null) {
	return ["blocked", "interrupted", "paused"].includes(report?.execution?.state ?? "");
}
export function parseReport(value: unknown): Report | null | undefined {
	if (value === null) return null;
	if (
		object(value) &&
		((value.execution != null && !execution(value.execution)) ||
			(value.history !== undefined &&
				(!Array.isArray(value.history) || value.history.length > 8 || !value.history.every(execution))) ||
			[value.pause, value.cancel, value.repair].some((v) => v !== undefined && typeof v !== "boolean"))
	) return undefined;
	if (object(value) && value.failure !== undefined && !text(value.failure)) return undefined;
	if (
		!object(value) || !text(value.revision) || !/^[0-9a-f]{32}$/.test(value.revision) ||
		!Number.isSafeInteger(value.updated) || typeof value.accepting !== "boolean" || !text(value.summary) ||
		!(value.target === null || target(value.target)) || !Array.isArray(value.steps) ||
		!value.steps.every((s) => object(s) && [s.target, s.phase, s.status, s.message].every(text))
	) return undefined;
	if (value.resume !== undefined) {
		const steps = value.steps;
		if (
			!Array.isArray(value.resume) || value.resume.length > steps.length ||
			!value.resume.every((i) => Number.isSafeInteger(i) && steps[i]?.status === "planned")
		) return undefined;
	}
	if (value.target !== null) {
		if (!text(value.generation) || !/^[a-f0-9]{64}$/.test(value.generation) || !object(value.dependencies)) {
			return undefined;
		}
		const edges = value.dependencies;
		const resources = new Set([
			"owner",
			...value.target.rooms.map((r) => "room/" + r.name),
			...Object.keys(value.target.bots).map((n) => "bot/" + n),
		]);
		for (const key of resources) {
			const deps = edges[key];
			if (!Array.isArray(deps) || deps.length > 65 || !deps.every((d) => text(d) && resources.has(d))) {
				return undefined;
			}
		}
	}
	return value as Report;
}

export function groups(cfg: Target, dependencies: Dependencies) {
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
					...(r.members === "all" ? [copy.all] : r.members),
					...(r.admit ? [copy.admission(r.admit)] : []),
				].join(
					", ",
				),
			})),
		},
		{
			key: "bots",
			title: copy.bots,
			rows: Object.entries(cfg.bots).map(([name, bot]) => {
				const previous = cfg.rename.find((r) => r.to === name)?.from;
				const requires = dependencies["bot/" + name];
				const seats = requires.filter((key) => key.startsWith("room/")).map(resource);
				return {
					key: "bot/" + name,
					requires,
					title: name,
					detail: [
						copy.agent(bot.harness, bot.permission),
						...(bot.project ? [copy.project(bot.project)] : []),
						...(cfg.operate_bots ? [copy.operated + cfg.owner] : []),
						...(previous ? [copy.rename + previous] : []),
						...(seats.length ? seats : [copy.dm]),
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

export function branches(cfg: Target, steps: Step[], dependencies: Dependencies) {
	const byTarget = new Map<string, Step[]>();
	for (const step of steps) {
		const list = byTarget.get(step.target);
		if (list) list.push(step);
		else byTarget.set(step.target, [step]);
	}
	const tree = groups(cfg, dependencies);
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
export function resource(key: string) {
	if (key === "deployment") return copy.title;
	if (key === "owner") return copy.shared;
	if (key === "rooms") return copy.rooms;
	if (key === "bots") return copy.bots;
	if (key.startsWith("room/")) return "#" + key.slice(5);
	return key.replace(/^bot\//, "");
}
export function remaining(report: Report) {
	return report.resume?.map((i) => report.steps[i]) ?? [];
}
export type Pending = { revision: string; node?: string; action?: "pause" | "resume" | "cancel" };
export function receipt(pending: Pending, report: Report) {
	if (report.revision === pending.revision) return;
	if (pending.action === "pause" || pending.action === "cancel") {
		return report.execution?.state === (pending.action === "pause" ? "paused" : "cancelled")
			? ""
			: copy.unconfirmed;
	}
	if (!report.accepting && report.execution?.state === "running") return;
	if (!pending.node) return "";
	return report.execution?.request === pending.revision && report.execution.node === pending.node
		? ""
		: copy.unconfirmed;
}
