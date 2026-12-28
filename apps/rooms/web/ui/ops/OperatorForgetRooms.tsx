import { focusUnplaced } from "../focus.ts";
import { useEffect, useLayoutEffect, useRef, useState } from "react";
import {
	operatorForgetMatching,
	operatorForgetMatchingEffect,
	operatorForgetMatchingEmpty,
	operatorForgetMatchingIncomplete,
	operatorForgetMatchingKeep,
	operatorForgettingMatching,
	operatorForgotMatching,
	operatorPreviewForgetRooms,
	operatorPrivateRoom,
	operatorRoomsToForget,
} from "../../../lib/text/operator.ts";
import { operatorSearchHasWords } from "../../../lib/operator_vocabulary.ts";
import { Button } from "../Button.tsx";
import { Confirm } from "../Confirm.tsx";
import { Said } from "../Said.tsx";
import { useRoomsState } from "../hooks.ts";
import { useRoomsSession } from "../controller/session.ts";
import type { OperatorForgetPreview, RoomsOperatorState } from "./capabilities.ts";
import { useOperatorActivity } from "./operator_activity.tsx";

export function OperatorForgetRooms(
	{ inventory, scopeReady }: {
		inventory: RoomsOperatorState;
		/** The search shown is the search typed, so a question asks about it. */
		scopeReady: boolean;
	},
) {
	const session = useRoomsSession();
	const activity = useOperatorActivity();
	const [reviewed, setPreview] = useState<OperatorForgetPreview | null>(null);
	const [previewError, setPreviewError] = useState("");
	// A preview answers the search it was asked under. An edited search takes
	// its question off the page in the same draw, and the effect forgets it.
	const preview = scopeReady ? reviewed : null;
	useEffect(() => {
		if (!scopeReady) setPreview(null);
	}, [scopeReady]);
	const [busy, setBusy] = useState(false);
	const action = useRoomsState(({ operatorForgetReceipt }) =>
		operatorForgetReceipt?.scope.selection === inventory.selection &&
			operatorForgetReceipt.scope.search === inventory.search &&
			operatorForgetReceipt.scope.referenceKind === inventory.referenceKind
			? operatorForgetReceipt
			: null
	);
	const receipt = action?.answer ?? null;
	const pending = action !== null && action.answer === null;
	const result = useRef<HTMLDivElement>(null);
	// The question goes when its act starts, so the line that says it is
	// running takes the focus the question held, and the answer takes it next.
	const running = useRef<HTMLParagraphElement>(null);
	useLayoutEffect(() => {
		if (pending && focusUnplaced()) running.current?.focus();
	}, [pending]);
	useEffect(() => {
		if ((receipt !== null || previewError !== "") && focusUnplaced()) {
			result.current?.focus();
		}
	}, [receipt, previewError]);
	const review = async () => {
		if (!activity.beginSweep()) return;
		setBusy(true);
		setPreviewError("");
		try {
			const answer = await session.previewForgetRooms(inventory);
			if (typeof answer === "string") setPreviewError(answer);
			else if (answer.rooms.length === 0) setPreviewError(operatorForgetMatchingEmpty);
			else setPreview(answer);
		} finally {
			setBusy(false);
			activity.endSweep();
		}
	};
	const notice = typeof receipt === "string"
		? receipt
		: receipt === null
		? previewError
		: receipt.refused !== ""
		? operatorForgetMatchingIncomplete(receipt.retired, receipt.refused)
		: operatorForgotMatching(receipt.retired);
	const succeeded = receipt !== null && typeof receipt !== "string" && receipt.refused === "";
	if (!operatorSearchHasWords(inventory.search)) return null;
	return (
		<>
			{pending ? <p role="status" ref={running} tabIndex={-1}>{operatorForgettingMatching}</p> : preview === null
				? (
					inventory.totals.stewardships > 0 && (
						<div className="actions">
							<Button
								id="operatorForgetRoomsAsk"
								variant="quiet"
								disabled={!scopeReady || activity.sweeping || activity.reading}
								busy={busy}
								onClick={review}
							>
								{operatorPreviewForgetRooms}
							</Button>
						</div>
					)
				)
				: (
					<>
						<ul className="entries" aria-label={operatorRoomsToForget}>
							{preview.rooms.map((room) => (
								<li key={room.name} className="entry">
									{room.label || operatorPrivateRoom}
									{(room.label === "" ||
										preview.rooms.some((candidate) =>
											candidate !== room && candidate.label === room.label
										)) && <small className="entry-meta">{room.name}</small>}
								</li>
							))}
						</ul>
						<Confirm
							id="operatorForgetRoomsConfirm"
							label={operatorForgetMatching(preview.rooms.length)}
							say={operatorForgetMatchingEffect}
							keep={operatorForgetMatchingKeep}
							commit={operatorForgetMatching(preview.rooms.length)}
							commitId="operatorForgetRoomsGo"
							busy={busy}
							commitDisabled={activity.sweeping || activity.reading}
							onKeep={() => setPreview(null)}
							onCommit={() => {
								void session.forgetMatchingRooms(inventory, preview);
								setPreview(null);
							}}
						/>
					</>
				)}
			{notice !== "" && (
				<div id="operatorForgetRoomsResult" ref={result} tabIndex={-1}>
					<Said kind={succeeded ? "success" : "failure"}>{notice}</Said>
				</div>
			)}
		</>
	);
}
