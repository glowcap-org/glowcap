// The saved configuration by the thing an operator would name: its rooms, its
// bots, and the shared session. The controller checks each membership and link
// as a resource of its own. Here each stands with the room or bot it is for.
import { deployment as copy } from "../../../../lib/text/deployment.ts";
import type { Branch, Row } from "./tree.ts";

/** The most pressing first. A subject stands as the first of these that it or
 * any of its parts does. */
const PRESSING: readonly Row["state"][] = [
	"unknown",
	"blocked",
	"removal",
	"reconciling",
	"modified",
	"waiting",
	"unchecked",
	"reconciled",
];

export interface Subject {
	readonly row: Row;
	/** The most pressing of its own standing and its parts'. */
	readonly standing: Pick<Row, "state" | "label">;
	/** The memberships and links of this subject that are not as saved. A bot's
	 * own row already tells its session's steps. */
	readonly parts: readonly Row[];
}

/** The subject a check is about. A membership belongs to its room. */
function subjectOf(key: string): string {
	const [kind, session, ...rest] = key.split("/");
	if (kind === "seat") return "room/" + rest.join("/");
	return kind === "operation" && session === "@shared" ? "owner" : "bot/" + session;
}

export function inventory(groups: readonly Branch[]) {
	const rows = (...keys: string[]) =>
		groups.filter((group) => keys.includes(group.key)).flatMap((group) => group.rows);
	const subjects = [
		{ key: "rooms", title: copy.rooms, rows: rows("rooms") },
		{ key: "bots", title: copy.bots, rows: rows("bots", "stopped", "removed") },
		{ key: "shared", title: copy.shared, rows: rows("shared") },
	];
	const known = new Set(subjects.flatMap((group) => group.rows.map((row) => row.key)));
	const parts = new Map<string, Row[]>();
	for (const row of rows("access", "memberships")) {
		if (row.state === "reconciled") continue;
		// A link for a session that is not on this page still has to be seen.
		const subject = subjectOf(row.key);
		const home = known.has(subject) ? subject : "owner";
		parts.set(home, [...parts.get(home) ?? [], row]);
	}
	return subjects.filter((group) => group.rows.length > 0).map((group) => {
		const all = group.rows.map((row): Subject => {
			const mine = parts.get(row.key) ?? [];
			const standing = mine.reduce(
				(first: Row, part) => PRESSING.indexOf(part.state) < PRESSING.indexOf(first.state) ? part : first,
				row,
			);
			return { row, standing, parts: mine };
		});
		const removal = ({ row }: Subject) => row.state === "removal";
		const looked = !all.some(({ row, parts }) => [row, ...parts].some((one) => one.state === "unchecked"));
		const standing = (state: Row["state"]) => all.filter((one) => one.standing.state === state).length;
		const [asSaved, unchecked] = [standing("reconciled"), standing("unchecked")];
		return {
			key: group.key,
			title: group.title,
			// A removal waits on the host, so it comes before the bots that stay.
			subjects: [...all.filter(removal), ...all.filter((one) => !removal(one))],
			/** Unknown until every row was looked at, as a repair looks at only its own. */
			asSaved: looked ? asSaved : undefined,
			unchecked,
			/** Whether a row without a mark can only be an unchecked one. Then the
			 * section says it once, and the marks are left to the rows that differ. */
			quiet: unchecked > 0 && asSaved === 0,
		};
	});
}
