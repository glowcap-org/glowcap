// Finding one row in a directory that holds a hundred thousand.
//
// The search belongs to the pane rather than to a section, because an operator
// arrives with a name, not with a category: type a nickname and every
// inventory narrows to that person's rows at once, and each count says how
// many of them there are. The directory does the matching, so the answer is
// about everything it holds rather than about the page this tab happens to
// have read.
//
// Typing does not ask on every keystroke. The pane waits until the operator
// stops, because each ask is a scan of every inventory, and answers that
// arrive out of order are dropped by comparing what was asked with what is in
// force.

import { useCallback, useEffect, useLayoutEffect, useRef, useState } from "react";
import {
	operatorCountsAll,
	operatorCountsMatching,
	operatorFilteredTo,
	operatorSearching,
	opsSearchClear,
	opsSearchLabel,
	opsSearchPlaceholder,
} from "../../../lib/text/ops.ts";
import { partTryAgain } from "../../../lib/text/page.ts";
import { operatorSearchHasWords } from "../../../lib/operator_vocabulary.ts";
import { Button } from "../Button.tsx";
import { Icon } from "../icons.tsx";
import { Said } from "../Said.tsx";
import { useRoomsSession } from "../controller/session.ts";
import type { OperatorReferenceKind } from "../../../lib/operator.ts";
import { useOperatorActivity } from "./operator_activity.tsx";
import { refusalText } from "../../../lib/text/failure.ts";
import { Input } from "../Input.tsx";

/** How long the pane waits after the last keystroke. Long enough that a
 * typed word is one scan rather than five, short enough to feel like the page
 * is answering as you type. */
const settleMs = 220;

export function OperatorSearch(
	{ selection, search, referenceKind, lists, onSettled }: {
		selection: string;
		search: string;
		referenceKind: OperatorReferenceKind | null;
		/** The lists shown. New ones for the search last asked for answer it,
		 * whoever read them, so its refusal goes. */
		lists: object;
		/** Whether the box shows the search the rows answer. Only this leaves
		 * the box, so typing redraws the box and not every list under it. */
		onSettled(settled: boolean): void;
	},
) {
	const session = useRoomsSession();
	const [typed, setTyped] = useState(search);
	const [busy, setBusy] = useState(false);
	const [why, setWhy] = useState("");
	const settled = typed === search && !busy && why === "";
	// Before the paint, so no frame offers a sweep of rows the box no longer names.
	useLayoutEffect(() => onSettled(settled), [onSettled, settled]);
	const { sweeping, reading } = useOperatorActivity();
	// Another read of these lists (a kind, a page, a refresh) is under way. It
	// carries the search and kind in force, so what is typed waits for it and
	// is then asked for within what it brought.
	const held = reading && !busy;
	const asked = useRef({ selection, search, referenceKind });
	const generation = useRef(0);
	const field = useRef<HTMLInputElement>(null);
	const submit = useCallback((wanted: string, kind: OperatorReferenceKind | null) => {
		void (async () => {
			const request = ++generation.current;
			asked.current = { selection, search: wanted, referenceKind: kind };
			setBusy(true);
			setWhy("");
			try {
				const refused = await session.searchOperator(selection, wanted, kind);
				if (generation.current === request) setWhy(refused);
			} catch (error) {
				if (generation.current === request) setWhy(refusalText(error));
			} finally {
				if (generation.current === request) setBusy(false);
			}
		})();
	}, [selection, session]);
	// The search in force is the store's, so a refresh from elsewhere (another
	// tab retiring rows, this pane's own sweep) cannot leave the box saying
	// something the rows do not answer.
	useEffect(() => {
		const moved = selection !== asked.current.selection || search !== asked.current.search;
		if (moved || referenceKind !== asked.current.referenceKind) {
			generation.current += 1;
			setBusy(false);
			setWhy("");
			asked.current = { selection, search, referenceKind };
			// A kind that arrives leaves what its reader typed meanwhile.
			if (moved) setTyped(search);
		}
	}, [selection, search, referenceKind]);
	useEffect(() => {
		if (search === asked.current.search && referenceKind === asked.current.referenceKind) setWhy("");
	}, [lists, search, referenceKind]);
	useEffect(() => {
		if (sweeping || held || typed === asked.current.search) return;
		const timer = setTimeout(() => {
			if (typed !== asked.current.search) submit(typed, asked.current.referenceKind);
		}, settleMs);
		return () => clearTimeout(timer);
	}, [sweeping, held, typed, submit]);

	return (
		<div className="ops-search">
			<div className="ops-search-field">
				<span className="ops-search-mark" aria-hidden="true">
					<Icon name="search" size={16} />
				</span>
				<Input
					id="operatorSearch"
					type="search"
					value={typed}
					autoComplete="off"
					spellCheck={false}
					disabled={sweeping}
					aria-label={opsSearchLabel}
					placeholder={opsSearchPlaceholder}
					ref={field}
					onChange={(event) => setTyped(event.currentTarget.value)}
					onKeyDown={(event) => {
						if (
							event.key === "Enter" && !event.nativeEvent.isComposing && !busy && !held &&
							(why !== "" || typed !== search)
						) {
							submit(
								typed,
								asked.current.referenceKind,
							);
						}
					}}
				/>
				{(typed !== "" || referenceKind !== null) && (
					<Button
						id="operatorSearchClear"
						className="ops-search-clear"
						type="button"
						variant="link"
						disabled={sweeping || held}
						onClick={() => {
							setTyped("");
							if (referenceKind !== null) submit("", null);
							// The button leaves with what it cleared.
							field.current?.focus();
						}}
					>
						{opsSearchClear}
					</Button>
				)}
			</div>
			<p className="hint" id="operatorSearchSaid" role="status">
				{busy
					? operatorSearching
					: referenceKind !== null
					? operatorFilteredTo(referenceKind, search)
					: operatorSearchHasWords(search)
					? operatorCountsMatching(search)
					: operatorCountsAll}
			</p>
			{why !== "" && (
				<>
					<Said kind="failure">{why}</Said>
					<div className="actions">
						<Button
							variant="quiet"
							disabled={sweeping}
							onClick={() => {
								// The button goes with the refusal it answers.
								field.current?.focus();
								submit(typed, asked.current.referenceKind);
							}}
						>
							{partTryAgain}
						</Button>
					</div>
				</>
			)}
		</div>
	);
}
