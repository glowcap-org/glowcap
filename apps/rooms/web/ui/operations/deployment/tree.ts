import { deployment as copy } from "../../../../lib/text/deployment.ts";
import { type Conditions, membership, type Report, sessions, states, type Target } from "./report.ts";

function sessionName(cfg: Target, key: string) {
	if (key === "@shared") return cfg.owner;
	const bot = cfg.bots[key];
	return bot?.state === "running" ? bot.nickname ?? key : key;
}

type Item = {
	key: string;
	title: string;
	/** The one line that tells this resource from its neighbors. */
	line?: string;
	/** A word that sorts it, such as a room's policy. */
	kind?: string;
	detail?: string;
	manager?: string;
	/** The settings its row shows in columns, by name. */
	cells?: Record<string, string>;
	/** The settings its row leaves for when it opens. */
	facts?: Record<string, string>;
};

function profile(name: string, bot: Extract<Target["bots"][string], { state: "running" }>) {
	const cells = {
		[copy.agent]: bot.harness,
		[copy.permission]: bot.permission,
		[copy.project]: bot.project ?? copy.noProject,
	};
	const facts: Record<string, string> = {};
	if (bot.nickname && bot.nickname !== name) facts[copy.key] = name;
	if (bot.model) facts[copy.model] = bot.model;
	if (bot.effort) facts[copy.effort] = bot.effort;
	return { cells, facts };
}

function groups(cfg: Target, conditions: Conditions): { key: string; title: string; rows: Item[] }[] {
	const label = (key: string) => sessionName(cfg, key);
	const eligible = sessions(cfg);
	const removals = new Set(Object.keys(cfg.bots).filter((k) => cfg.bots[k].state === "removed"));
	for (const key of Object.keys(conditions)) {
		if (key.startsWith("remove/")) removals.add(key.slice(7));
	}
	function ownership(key: string) {
		const managed = conditions[key]?.managed;
		return managed === undefined ? {} : { [copy.omission]: managed ? copy.managed : copy.unmanaged };
	}
	const receives = (session: string) =>
		cfg.operations.filter((op) => op.session === session).map((op) => op.capability).join(", ");
	return [
		{
			key: "shared",
			title: copy.shared,
			rows: [{
				key: "owner",
				title: cfg.owner,
				line: copy.session,
				...(receives("@shared") && { facts: { [copy.receives]: receives("@shared") } }),
			}],
		},
		{
			key: "sessions",
			title: copy.sessions,
			rows: Object.entries(cfg.bots).flatMap(([name, bot]) => {
				if (bot.state !== "running") return [];
				const key = "session/" + name;
				const check = conditions[key];
				if (!check || (check.status === "current" && !check.needs.length)) return [];
				return [{ key, title: copy.botSession(label(name)), ...profile(name, bot), detail: copy.prepare }];
			}),
		},
		{
			key: "rooms",
			title: copy.rooms,
			rows: cfg.rooms.map((room) => {
				const manager = label(room.manager);
				const facts: Record<string, string> = {};
				const { named, rules } = membership(room);
				if (rules.length) {
					if (named.length) facts[copy.namedMembers] = named.join(", ");
					facts[copy.membershipRule] = rules.map((rule) =>
						rule.kind === "session" ? copy.allSessions : copy.runningBots(rule.project, rule.harness)
					).join(" or ");
				}
				const selected = eligible.filter((key) => conditions[`seat/${key}/${room.name}`]);
				if (room.admit?.length) facts[copy.admission] = room.admit.map(label).join(", ");
				facts[copy.members] = selected.map(label).join(", ") || copy.noMembers;
				return {
					key: "room/" + room.name,
					title: "#" + room.name,
					line: copy.roomLine(manager, selected.length),
					kind: room.policy,
					manager,
					cells: {
						[copy.policy]: room.policy,
						[copy.manager]: manager,
						[copy.members]: String(selected.length),
					},
					facts,
					detail: copy.membershipScope,
				};
			}),
		},
		{
			key: "bots",
			title: copy.bots,
			rows: Object.entries(cfg.bots).flatMap(([name, bot]) => {
				if (bot.state !== "running") return [];
				const key = "bot/" + name;
				const { cells, facts: agent } = profile(name, bot);
				// What every bot has comes first, so it keeps its column from bot to bot.
				const facts: Record<string, string> = {
					[copy.operators]: bot.operators.map(label).join(", ") || copy.noOperators,
					...ownership(key),
					...agent,
				};
				if (receives(name)) facts[copy.receives] = receives(name);
				facts[copy.rooms] = conditions[key].rooms.map((room) => "#" + room).join(", ") || copy.dm;
				return {
					key,
					title: label(name),
					line: copy.botLine(bot.harness, bot.permission, bot.project),
					cells,
					facts,
				};
			}),
		},
		{
			key: "access",
			title: copy.access,
			rows: Object.entries(conditions).flatMap(([key, row]) =>
				!key.startsWith("seat/") && row.access
					? [{
						key,
						title: row.access,
						detail: key.startsWith("control/") ? copy.botControl : copy.operation,
					}]
					: []
			),
		},
		{
			key: "memberships",
			title: copy.memberships,
			rows: Object.entries(conditions).flatMap(([key, row]) =>
				key.startsWith("seat/") && row.access ? [{ key, title: row.access, detail: copy.membership }] : []
			),
		},
		{
			key: "stopped",
			title: copy.stopped,
			rows: Object.keys(cfg.bots).filter((k) => cfg.bots[k].state === "stopped").map((name) => ({
				key: "stop/" + name,
				title: name,
				line: copy.stopped,
				detail: copy.stop,
				facts: ownership("stop/" + name),
			})),
		},
		{
			key: "removed",
			title: copy.removed,
			rows: [...removals].sort().map((name) => {
				const key = "remove/" + name;
				return {
					key,
					title: name,
					line: copy.removed,
					detail: conditions[key]?.status === "current"
						? conditions[key].managed ? copy.forget : copy.removalDone
						: cfg.bots[name]
						? copy.removal
						: copy.omitted,
				};
			}),
		},
	].filter((group) => group.rows.length);
}
function stateLabel(group: string, state: keyof typeof copy.states) {
	if (state === "reconciled") {
		if (group === "removed") return copy.absent;
		if (group === "stopped") return copy.offline;
	}
	return copy.states[state];
}

export function branches(cfg: Target, conditions: Conditions) {
	return groups(cfg, conditions).map((group) => {
		const rows = group.rows.map((row) => {
			const check = conditions[row.key];
			const status = check?.status ?? "unchecked";
			// The host clears the record of a bot that is gone, so that is still work.
			const removal = group.key === "removed" &&
				(status === "pending" || (status === "current" && check?.managed));
			const state = removal ? "removal" : states[status];
			return {
				...row,
				state,
				label: stateLabel(group.key, state),
				messages: check?.messages ?? [],
				needs: check?.needs.map((key) => resource(key, cfg, conditions)) ?? [],
			};
		});
		return { ...group, rows, changes: rows.filter((row) => row.state === "modified") };
	});
}

/** What the plan asks of someone: work under way, problems somebody has to look
 * into, removals only the host can apply, and the groups with changes an
 * operator can review. A row that only waits on another is told through the one
 * it waits on. */
export function work(groups: readonly Branch[]) {
	const rows = groups.flatMap((group) => group.rows);
	const changes = groups.filter((group) => group.changes.length > 0);
	return {
		working: rows.filter((row) => row.state === "reconciling"),
		problems: rows.filter((row) =>
			row.state === "unknown" || (row.state === "blocked" && (!row.needs.length || row.messages.length > 0))
		),
		removals: rows.filter((row) => row.state === "removal"),
		changes,
		toReview: changes.reduce((sum, group) => sum + group.changes.length, 0),
	};
}

/** The rows of one approved repair, each step told once. A bot's row repeats
 * the steps of its session and of every room it joins, so a repair of bots is
 * told by the bots, and any other by the rows it is for. */
export function told(rows: readonly Row[], approved: string): Row[] {
	if (approved !== "bots" && !approved.startsWith("bot/")) return rows.filter(({ key }) => !key.startsWith("bot/"));
	const bots = new Set(rows.map((row) => row.key).filter((key) => key.startsWith("bot/")));
	return rows.filter(({ key }) => !/^(session|seat)\//.test(key) || !bots.has("bot/" + key.split("/")[1]));
}

/** What stopped the last run as a whole. An operator asked for a withdrawal,
 * so that is no trouble. */
export function stops({ conditions, receipts }: Report): { said: string; asked: boolean }[] {
	return (conditions.deployment?.messages ?? []).map((said) => ({
		said,
		asked: receipts?.some((ack) => ack.withdrawn && ack.reason === said) ?? false,
	}));
}

export function resource(key: string, cfg: Target | null, conditions: Conditions) {
	const label = (name: string) => cfg ? sessionName(cfg, name) : name;
	if (conditions[key]?.access) return conditions[key].access;
	if (key === "owner") return cfg?.owner ?? copy.shared;
	if (key === "deployment") return copy.title;
	if (key === "rooms") return copy.rooms;
	if (key === "bots") return copy.bots;
	if (key === "access") return copy.access;
	if (key === "memberships") return copy.memberships;
	if (key.startsWith("session/")) return copy.botSession(label(key.slice(8)));
	if (key.startsWith("room/")) return "#" + key.slice(5);
	return key.startsWith("bot/") ? label(key.slice(4)) : key;
}

export type Branch = ReturnType<typeof branches>[number];
export type Row = Branch["rows"][number];

// Use the controller's exact keys. A room and a bot can have the same name.
// Each dependent appears once even when several paths lead to it.
export function dependencies(groups: Branch[], conditions: Conditions) {
	const children = new Map<string, Row[]>();
	for (const group of groups) {
		for (const row of group.rows) {
			for (const parent of conditions[row.key]?.needs ?? []) {
				const list = children.get(parent);
				if (list) list.push(row);
				else children.set(parent, [row]);
			}
		}
	}
	return (root: Row) => {
		const seen = new Set([root.key]);
		const result: Row[] = [];
		for (const key of seen) {
			for (const row of children.get(key) ?? []) {
				if (seen.has(row.key)) continue;
				seen.add(row.key);
				result.push(row);
			}
		}
		return result;
	};
}
