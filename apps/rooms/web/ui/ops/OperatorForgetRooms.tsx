import { useEffect, useRef, useState } from "react";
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
} from "../../../lib/text/operator.ts";
import { operatorSearchHasWords } from "../../../lib/operator_vocabulary.ts";
import { Button } from "../Button.tsx";
import { Confirm } from "../Confirm.tsx";
import { Said } from "../Said.tsx";
import { useRoomsState } from "../hooks.ts";
import { useRoomsSession } from "../controller/session.ts";
import type { OperatorForgetPreview, RoomsOperatorState } from "./capabilities.ts";
import { useOperatorActivity } from "./operator_activity.tsx";

export function OperatorForgetRooms({ inventory }: { inventory: RoomsOperatorState }) {
	const session = useRoomsSession();
	const activity = useOperatorActivity();
	const [preview, setPreview] = useState<OperatorForgetPreview | null>(null);
	const [previewError, setPreviewError] = useState("");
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
	useEffect(() => {
		if ((receipt !== null || previewError !== "") && document.activeElement === document.body) {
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
			{pending ? <p role="status">{operatorForgettingMatching}</p> : preview === null
				? (
					inventory.totals.stewardships > 0 && (
						<div className="actions">
							<Button
								id="operatorForgetRoomsAsk"
								variant="quiet"
								disabled={activity.sweeping || activity.reading}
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
						<ul className="entries" aria-label={operatorPreviewForgetRooms}>
							{preview.rooms.map((room) => (
								<li key={room.name}>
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
