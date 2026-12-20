import { deployment as copy } from "../../../lib/text/deployment.ts";
// The directory is remote. Only a complete report describes a saved target.
export type Step = { target: string; phase: string; status: string; message: string };
type Room = { name: string; policy: string; members: string[] };
type Target = {
	owner: string;
	operations: boolean;
	operate_bots: boolean;
	bots: string[];
	rooms: Room[];
	retire: string[];
	rename: { from: string; to: string }[];
};
export type Report = {
	last?: { node: string; updated: number; ok: boolean; message: string };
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
		typeof value.operate_bots === "boolean" && names(value.bots) &&
		names(value.retire) && Array.isArray(value.rename) &&
		value.rename.every((r) => object(r) && text(r.from) && text(r.to)) && Array.isArray(value.rooms) &&
		value.rooms.length <= 64 &&
		value.rooms.every((r) => object(r) && text(r.name) && text(r.policy) && names(r.members));
}
export function parseReport(value: unknown): Report | null | undefined {
	if (value === null) return null;
	if (object(value) && value.last !== undefined) {
		const { last } = value;
		if (
			!object(last) || !text(last.node) || !Number.isSafeInteger(last.updated) || typeof last.ok !== "boolean" ||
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
			title: copy.shared,
			rows: [{
				key: "owner",
				title: cfg.owner,
				detail: cfg.operations ? copy.operations : copy.manager,
			}],
		},
		{
			title: copy.rooms,
			rows: cfg.rooms.map((r) => ({
				key: "room/" + r.name,
				title: "#" + r.name,
				detail: [r.policy, copy.managed + cfg.owner, ...r.members].join(", "),
			})),
		},
		{
			title: copy.bots,
			rows: cfg.bots.map((name) => {
				const previous = cfg.rename.find((r) => r.to === name)?.from;
				const seats = cfg.rooms.filter((r) => r.members.includes(name)).map((r) => "#" + r.name);
				return {
					key: "bot/" + name,
					title: name,
					detail: [
						...(cfg.operate_bots ? [copy.operated + cfg.owner] : []),
						...(previous ? [copy.rename + previous] : []),
						...seats,
					].join(", ") ||
						copy.dm,
				};
			}),
		},
		{
			title: copy.retired,
			rows: cfg.retire.map((name) => ({
				key: "retire/" + name,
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
		: current.some((s) => ["current", "ready"].includes(s.status))
		? copy.states.reconciled
		: !phase
		? copy.states.unchecked
		: phase === "apply"
		? copy.states.reconciling
		: copy.states.checking;
	return { state, messages };
}
