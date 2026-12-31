// The rows of the unfinished changes, each one retained operation named from
// its original request, with the act that moves it on. Each change is its own,
// so acting on the ticked ones is each row's act on every one of them at once,
// and what one meets is said on its row. It loads inside the open card, which
// keeps what outlives it: the acts still running and what became of them.
import { useState } from "react";
import { Button } from "../controls/Button.tsx";
import { MovingRows } from "../controls/MovingRows.tsx";
import { Said } from "../controls/Said.tsx";
import { Confirm } from "../controls/Confirm.tsx";
import { Tick, TickAll, TickBar, TickName } from "../controls/TickBar.tsx";
import { useManagedSession } from "../session/managed/context.tsx";
import type { OpenChange } from "../session/managed/changes/open_changes.ts";
import { isRetainedCommandIntent } from "../session/managed/rooms/admission.ts";
import { useRoomsProjection, useRoomsState } from "../hooks.ts";
import { sentLineShown } from "../store.ts";
import { recoveryFinish, recoveryLetGoAsk, recoveryStatus } from "../../../lib/text/recovery.ts";
import {
	recoveryFinishAll,
	recoveryKeep,
	recoveryLetGo,
	recoveryLetGoLabel,
	recoveryLetGoMany,
	recoveryLetGoOf,
	recoveryLetGoRest,
	recoveryLetGoSay,
	recoveryLetGoSend,
	recoveryLetGoSends,
	recoveryLetGoSendsUnshown,
	recoveryLetGoSendUnshown,
	recoveryOperationDetails,
	recoveryPickUp,
	recoveryPickUpAll,
	recoveryRowHint,
	recoverySubject,
	recoveryWords,
} from "../../../lib/text/recovery_list.ts";
import { asking as askingAct } from "../../../lib/text/ops.ts";
import type { RecoveryActs } from "./recovery_acts.ts";

type LetGoState = keyof typeof recoveryLetGoSay;
/** The changes a question about letting go is asked of, each as it stood then.
 * A background retry that briefly changes a row cannot take it away. */
type Asked = ReadonlyMap<string, LetGoState>;

function letGoState({ letGo, state }: OpenChange): LetGoState | null {
	return letGo && state in recoveryLetGoSay ? state as LetGoState : null;
}
/** A change that went through is finished, and any other is picked back up. */
const finishes = ({ state }: OpenChange) => state === "committed" || state === "saving";

const LET_GO_STATES = Object.keys(recoveryLetGoSay) as LetGoState[];

export function SessionRecoveryList({ items, reading, acts: { acting, said, run }, onLeft }: {
	/** At least one. */
	items: readonly OpenChange[];
	/** More may come with the read that is still out. */
	reading: boolean;
	acts: RecoveryActs;
	/** The row or the question that held the focus is gone. */
	onLeft(): void;
}) {
	const session = useManagedSession();
	const projection = useRoomsProjection();
	const convs = useRoomsState((state) => state.convs);
	/** `row` is the change whose row asks, or null when the ticked ones do, of
	 * which `rest` cannot be let go. */
	const [asking, setAsking] = useState<{ row: string | null; of: Asked; rest: number } | null>(null);
	/** Null until the reader ticks something. */
	const [ticks, setTicks] = useState<ReadonlySet<string> | null>(null);
	const conversation = (id: string) => {
		for (const row of convs.values()) if (row.type !== "directory" && row.persistId === id) return row.id;
		return null;
	};
	const diagnostics = new Map(
		[...session.effects.diagnostics, ...session.actions.diagnostics].map((row) => [row.operation, row]),
	);
	const intents = new Map<string, readonly unknown[] | Record<string, unknown>>();
	for (const operation of session.pendingOperations) intents.set(operation.id, operation.request.originalIntent());
	const isSend = (id: string) => {
		const original = intents.get(id);
		return Array.isArray(original) ? original[2] === "say" : original != null && "upload" in original;
	};
	const subject = (id: string) => {
		const original = intents.get(id);
		if (
			isRetainedCommandIntent(original) &&
			original[3].every((arg): arg is string => typeof arg === "string")
		) {
			return recoverySubject(original[2], original[3], conversation);
		}
		if (original != null && !Array.isArray(original) && "upload" in original) {
			return recoverySubject("upload", [String(original.conversation)], conversation);
		}
		return recoverySubject("", [], conversation);
	};
	const words = (id: string) => {
		const original = intents.get(id);
		if (!isRetainedCommandIntent(original) || sentLineShown(projection, id)) return null;
		if (!original[3].every((arg): arg is string => typeof arg === "string")) return null;
		return recoveryWords(original[2], original[3]);
	};
	/** What letting `of` go costs, a line for each way they stand, and that the
	 * `rest` ticked with them stay. */
	const letGoSaid = (of: Asked, rest: number) => {
		const [only] = of.values();
		const one = of.size === 1;
		const sends = [...of.keys()].filter(isSend);
		const said = one ? [recoveryLetGoSay[only]] : LET_GO_STATES.flatMap((state) => {
			const here = [...of.values()].filter((held) => held === state).length;
			return here === 0 ? [] : [recoveryLetGoMany[state](here)];
		});
		if (sends.some((id) => sentLineShown(projection, id))) said.push(one ? recoveryLetGoSend : recoveryLetGoSends);
		if (sends.some((id) => !sentLineShown(projection, id))) {
			said.push(one ? recoveryLetGoSendUnshown : recoveryLetGoSendsUnshown);
		}
		if (rest > 0) said.push(recoveryLetGoRest(rest));
		return said;
	};
	const actable = items.filter((item) => item.act != null || letGoState(item) != null);
	const chosen = actable.filter(({ id }) => ticks?.has(id));
	const every = chosen.length > 0 && chosen.length === actable.length;
	const still = chosen.filter(({ id }) => !acting.has(id));
	const moves = still.filter((item) => item.act != null);
	const goes = new Map(still.flatMap((item) => {
		const state = letGoState(item);
		return state == null ? [] : [[item.id, state] as const];
	}));
	// One row has its own acts, unless it is what is left of several.
	const offered = ticks != null || actable.length > 1;
	const choose = (next: ReadonlySet<string>) => {
		setTicks(next);
		setAsking((asked) => asked?.row === null ? null : asked);
	};
	const letGo = async (id: string) => {
		// Its own question stays when it could not go.
		if (await run(id, "release", subject(id))) setAsking((asked) => asked?.row === id ? null : asked);
	};
	const move = ({ id, act }: OpenChange) => {
		if (act != null) void run(id, act, subject(id));
	};
	const askedOfChosen = asking?.row === null ? asking.of : null;
	const [cost, ...costs] = asking?.row === null ? letGoSaid(asking.of, asking.rest) : [];
	return (
		<div className="group well">
			{offered && (
				<TickBar>
					<TickAll
						id="recoveryChooseAll"
						count={chosen.length}
						every={every}
						busy={actable.length === 0}
						onPress={() => choose(new Set(every ? [] : actable.map(({ id }) => id)))}
					>
						{askedOfChosen == null && goes.size > 0 && (
							<Button
								id="recoveryLetGoChosen"
								variant="quiet"
								aria-label={askingAct(recoveryLetGoOf(goes.size))}
								onClick={() => setAsking({ row: null, of: goes, rest: still.length - goes.size })}
							>
								{recoveryLetGoAsk}
							</Button>
						)}
						{askedOfChosen == null && moves.length > 0 && (
							<Button
								variant="quiet"
								aria-label={(moves.every(finishes) ? recoveryFinishAll : recoveryPickUpAll)(
									moves.length,
								)}
								onClick={() => moves.forEach(move)}
							>
								{moves.every(finishes) ? recoveryFinish : recoveryPickUp}
							</Button>
						)}
					</TickAll>
					{askedOfChosen != null && (
						<Confirm
							label={recoveryLetGoOf(askedOfChosen.size)}
							say={cost}
							keep={recoveryKeep}
							commit={recoveryLetGoOf(askedOfChosen.size)}
							onKeep={() => setAsking(null)}
							onOpenerGone={() => document.getElementById("recoveryChooseAll")?.focus()}
							onCommit={() => {
								setAsking(null);
								for (const id of askedOfChosen.keys()) void letGo(id);
							}}
						>
							{costs.map((line) => <p key={line}>{line}</p>)}
						</Confirm>
					)}
				</TickBar>
			)}
			<MovingRows data-ticks={offered || undefined}>
				<ul className="entries" id="sessionRecoveryList" aria-busy={reading}>
					{items.map((item) => {
						const lets = letGoState(item);
						const typed = words(item.id);
						const asked = asking?.row === item.id ? asking.of : null;
						const doing = acting.get(item.id);
						return (
							<li
								className="entry"
								key={item.id}
								data-operation={item.id}
								data-status={item.status}
								data-resumable={item.resumable === true}
							>
								<div className="entry-head" data-one-line>
									<TickName
										tick={offered && (item.act != null || lets != null) && (
											<Tick
												name={subject(item.id)}
												checked={ticks?.has(item.id) ?? false}
												onTick={(ticked) => {
													const next = new Set(ticks);
													if (ticked) next.add(item.id);
													else next.delete(item.id);
													choose(next);
												}}
											/>
										)}
									>
										{subject(item.id)}
									</TickName>
									<span
										className="tag"
										data-tone={item.state === "unknown"
											? "warn"
											: finishes(item)
											? undefined
											: "quiet"}
									>
										{recoveryStatus[item.state]}
									</span>
									{asked == null && (item.act != null || lets != null) && (
										<div className="actions">
											{lets != null && (
												<Button
													variant="quiet"
													busy={doing === "release"}
													disabled={doing != null}
													onClick={() =>
														setAsking({
															row: item.id,
															of: new Map([[item.id, lets]]),
															rest: 0,
														})}
												>
													{recoveryLetGoAsk}
												</Button>
											)}
											{item.act != null && (
												<Button
													variant="quiet"
													busy={doing === item.act}
													disabled={doing != null}
													onClick={() => move(item)}
												>
													{finishes(item) ? recoveryFinish : recoveryPickUp}
												</Button>
											)}
										</div>
									)}
								</div>
								{typed != null && <p className="hint">{typed}</p>}
								<p className="hint guidance">{recoveryRowHint[item.state]}</p>
								{asked != null && (
									<Confirm
										label={recoveryLetGoLabel}
										say={letGoSaid(asked, 0).join(" ")}
										keep={recoveryKeep}
										commit={recoveryLetGo}
										busy={doing === "release"}
										onKeep={() => setAsking(null)}
										onOpenerGone={onLeft}
										onCommit={() => void letGo(item.id)}
									/>
								)}
								{said[item.id] && <Said kind="failure">{said[item.id]}</Said>}
								{
									/* What the session recorded about this operation, for whoever has
							   to diagnose it: after everything the reader decides from, and
							   folded, because few readers need it. */
								}
								{diagnostics.has(item.id) && (
									<details className="disclosure fold">
										<summary>{recoveryOperationDetails}</summary>
										<pre className="error-body">{JSON.stringify(diagnostics.get(item.id), null, 2)}</pre>
									</details>
								)}
							</li>
						);
					})}
				</ul>
			</MovingRows>
		</div>
	);
}
