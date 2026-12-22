import { deployment as copy } from "../../../../lib/text/deployment.ts";
import { type Conditions, states, type Target } from "./report.ts";

function sessionName(cfg: Target, key: string) {
	if (key === "@shared") return cfg.owner;
	const bot = cfg.bots[key];
	return bot?.state === "running" ? bot.nickname ?? key : key;
}

function profile(name: string, bot: Extract<Target["bots"][string], { state: "running" }>) {
	const settings = [copy.agent(bot.harness, bot.permission)];
	if (bot.nickname && bot.nickname !== name) settings.push(copy.key + name);
	if (bot.project) settings.push(copy.project(bot.project));
	if (bot.model) settings.push(copy.model(bot.model));
	if (bot.effort) settings.push(copy.effort(bot.effort));
	return settings.join(", ");
}

function groups(cfg: Target, conditions: Conditions) {
	const label = (key: string) => sessionName(cfg, key);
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
			rows: Object.entries(cfg.bots).flatMap(([name, bot]) => {
				if (bot.state === "stopped") return [];
				const key = "session/" + name;
				const check = conditions[key];
				if (!check || (check.status === "current" && !check.needs.length)) return [];
				return [{ key, title: copy.botSession(label(name)), detail: profile(name, bot) + ". " + copy.prepare }];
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
						profile(name, bot),
						...bot.operators.map((key) => copy.operated + label(key)),
						...(seats.length ? seats : [copy.dm]),
					].join(", "),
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
				detail: copy.stop,
			})),
		},
	].filter((group) => group.rows.length);
}
export function branches(cfg: Target, conditions: Conditions) {
	return groups(cfg, conditions).map((group) => {
		const rows = group.rows.map((row) => {
			const check = conditions[row.key];
			return {
				...row,
				state: states[check?.status ?? "unchecked"],
				messages: check?.messages ?? [],
				needs: check?.needs.map((key) => resource(key, cfg, conditions)) ?? [],
			};
		});
		const state = Object.values(states).find((key) => rows.some((row) => row.state === key)) ?? "unchecked";
		const changes = rows.filter((row) => row.state === "modified");
		const current = rows.filter((row) => row.state === "reconciled").length;
		return { ...group, rows, state, changes, current };
	});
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
