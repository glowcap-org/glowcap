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

import { useCallback, useEffect, useRef, useState } from "react";
import {
	operatorCountsAll,
	operatorCountsMatching,
	operatorFilteredTo,
	operatorSearching,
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
	{ selection, search, referenceKind, typed, setTyped, busy, setBusy }: {
		selection: string;
		search: string;
		referenceKind: OperatorReferenceKind | null;
		typed: string;
		setTyped(value: string): void;
		busy: boolean;
		setBusy(value: boolean): void;
	},
) {
	const session = useRoomsSession();
	const { sweeping } = useOperatorActivity();
	const [why, setWhy] = useState("");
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
	}, [selection, session, setBusy]);
	// The search in force is the store's, so a refresh from elsewhere (another
	// tab retiring rows, this pane's own sweep) cannot leave the box saying
	// something the rows do not answer.
	useEffect(() => {
		if (
			selection !== asked.current.selection || search !== asked.current.search ||
			referenceKind !== asked.current.referenceKind
		) {
			generation.current += 1;
			setBusy(false);
			setWhy("");
			asked.current = { selection, search, referenceKind };
			setTyped(search);
		}
	}, [selection, search, referenceKind, setBusy, setTyped]);
	useEffect(() => {
		if (sweeping || typed === asked.current.search) return;
		const timer = setTimeout(() => {
			if (typed !== asked.current.search) submit(typed, referenceKind);
		}, settleMs);
		return () => clearTimeout(timer);
	}, [sweeping, typed, referenceKind, submit]);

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
							event.key === "Enter" && !event.nativeEvent.isComposing && !busy &&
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
						disabled={sweeping}
						onClick={() => {
							setTyped("");
							if (referenceKind !== null) submit("", null);
						}}
					>
						Clear
					</Button>
				)}
			</div>
			<p className="hint" id="operatorSearchSaid" role="status">
				{busy
					? operatorSearching
					: referenceKind !== null
					? operatorFilteredTo(referenceKind)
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
