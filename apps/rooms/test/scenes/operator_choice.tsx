// The rooms an operator ticks, over a directory the page's test changes.
import { type ComponentProps, useState } from "react";
import { filterTerms } from "../../lib/operator/vocabulary.ts";
import { operatorForgetRetiring } from "../../lib/text/operator.ts";
import { SessionActsProvider } from "../../web/ui/session/acts.ts";
import type { RoomsOperatorState, StewardshipView } from "../../web/ui/state/operations/capabilities.ts";
import { OperatorActivityProvider } from "../../web/ui/operations/operator_activity.tsx";
import { useOperatorActs } from "../../web/ui/operations/operator_acts.tsx";
import { useOperatorChoice } from "../../web/ui/operations/OperatorChoice.tsx";
import { OperatorInventory } from "../../web/ui/operations/OperatorInventory.tsx";
import { OperatorRowHead } from "../../web/ui/operations/OperatorRow.tsx";
import { standingParts } from "../../web/ui/behavior/make_room.ts";
import { createOperatorActivity } from "../../web/ui/session/operations/operator_activity.ts";
import { fakeHandle } from "../support/attached_link.ts";

export interface ChoosingPage {
	/** Put `names` in the directory, those in `joined` with somebody in them. */
	hold(names: readonly string[], joined?: readonly string[], version?: string): void;
	/** What the last act on the rooms was asked with. */
	sent(): readonly (readonly string[])[];
}

/** The first page holds two rooms, and the rest come with the next. */
const FIRST = 2;

const stewardship = (name: string, joined: boolean, version: string): StewardshipView => ({
	name,
	label: name,
	visibility: "private",
	version,
	stewardLink: null,
	managerLink: null,
	bridged: false,
	members: joined ? 1 : 0,
	expiresAt: null,
});

function Rooms({ state }: { state: RoomsOperatorState }) {
	const choice = useOperatorChoice(state);
	const acts = useOperatorActs(state.selection);
	return (
		<div ref={standingParts}>
			<OperatorInventory
				id="choosing"
				category="stewardships"
				words={{ title: "Rooms", lead: "Rooms to tick.", empty: "No rooms." }}
				state={state}
				acts={acts}
				scopeReady
				choose={{ category: "stewardships", words: operatorForgetRetiring, choice }}
			>
				<ul>
					{state.stewardships.map((row) => (
						<li key={row.name}>
							<OperatorRowHead tick={choice.tick("stewardships", row, row.name)} name={row.name} />
						</li>
					))}
				</ul>
			</OperatorInventory>
		</div>
	);
}

/** Each read and each room forgotten waits for `ask`. */
export function Choosing({ ask }: { ask: () => Promise<void> }) {
	const [{ page, acts }] = useState(() => {
		let rows: StewardshipView[] = [];
		let shown = FIRST;
		let filter = "";
		const held = () =>
			filterTerms(filter, "stewardships").includes("-occupied")
				? rows.filter(({ members }) => members === 0)
				: rows;
		let draw = (_: RoomsOperatorState) => {};
		const sent: (readonly string[])[] = [];
		const state = () =>
			fakeHandle<RoomsOperatorState>({
				selection: "first",
				search: "",
				filter,
				links: [],
				registrations: [],
				sessions: [],
				rooms: [],
				references: [],
				stewardships: held().slice(0, shown),
				next: {
					...fakeHandle<RoomsOperatorState["next"]>({}),
					stewardships: held().length > shown ? "more" : null,
				},
				totals: { ...fakeHandle<RoomsOperatorState["totals"]>({}), stewardships: held().length },
			});
		const read = () => ask().then(() => (draw(state()), ""), (error: Error) => error.message);
		const hold: ChoosingPage["hold"] = (names, joined = [], version = "1") => {
			rows = names.map((name) => stewardship(name, joined.includes(name), version));
			draw(state());
		};
		return {
			page: {
				state: state(),
				follow(set: (state: RoomsOperatorState) => void) {
					draw = set;
					Object.assign(globalThis, { choosing: { hold, sent: () => sent } satisfies ChoosingPage });
				},
			},
			acts: fakeHandle<ComponentProps<typeof SessionActsProvider>["value"]>({
				operatorActivity: createOperatorActivity(),
				runOperatorInventoryAction: (_selection, request) => request(),
				searchOperator: (_selection, _search, wanted = filter) =>
					ask().then(() => {
						if (wanted !== filter) shown = FIRST;
						filter = wanted;
						draw(state());
						return "";
					}, (error: Error) => error.message),
				loadMoreOperator: (_category, onward) => {
					const last = shown;
					shown = Infinity;
					return read().then((why) => {
						if (onward?.() !== false) return why;
						shown = last;
						draw(state());
						return why;
					});
				},
				operatorReach: {
					hold: () => (batch) =>
						ask().then(() => {
							if (!("rows" in batch)) throw new Error("expected chosen rooms");
							const asked = batch.rows;
							sent.push(...asked);
							rows = rows.filter((row) => !asked.some(([name]) => name === row.name));
							return { retired: asked.length, remaining: 0, refused: "" };
						}),
					selection: () => "first",
					refresh: () => Promise.resolve(draw(state())),
				},
			}),
		};
	});
	const [state, setState] = useState(page.state);
	useState(() => page.follow(setState));
	return (
		<SessionActsProvider value={acts}>
			<OperatorActivityProvider>
				<Rooms state={state} />
			</OperatorActivityProvider>
		</SessionActsProvider>
	);
}
