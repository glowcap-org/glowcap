// The card over the Room authority list for one room's links. What it holds
// (`OperatorRoomLinksForm.tsx`) loads as it opens.

import { useEffect, useEffectEvent } from "react";
import type { StewardshipView } from "../state/operations/capabilities.ts";
import { operatorRoomLinksCardTitle, operatorRoomLinksLead, operatorRoomNamed } from "../../../lib/text/operator.ts";
import { Submodal } from "../controls/Submodal.tsx";
import type { OperatorActs } from "./operator_acts.tsx";
import { arriving, kept } from "../behavior/lazy.ts";
import { LatePart } from "../controls/Loading.tsx";

const loadLinksForm = kept(() => import("./OperatorRoomLinksForm.tsx"));

const OperatorRoomLinksForm = arriving(loadLinksForm, (module) => module.OperatorRoomLinksForm);

const KINDS = ["manager", "moderator", "forget"] as const;
export type RoomLinkKind = typeof KINDS[number];

/** What an act on one part of `row`'s card is kept under. */
export const roomLinkKey = (kind: RoomLinkKind, row: StewardshipView) => `${kind}:${row.name}`;

export function OperatorRoomLinksCard(
	{ row, open, onClose, acts }: {
		row: StewardshipView;
		open: boolean;
		onClose(): void;
		acts: OperatorActs;
	},
) {
	const title = operatorRoomNamed(row.label, row.name);
	// A question or a refusal belongs to the card that raised it, and closing
	// the card ends it, whether its reader closed it or its room left the
	// list. An act still running then answers as a notice.
	const dismiss = useEffectEvent(() => acts.dismiss(KINDS.map((kind) => roomLinkKey(kind, row))));
	useEffect(() => {
		if (!open) dismiss();
	}, [open]);
	return (
		<Submodal
			title={operatorRoomLinksCardTitle(title)}
			titleId="operatorRoomLinksTitle"
			className="operator-room-links"
			open={open}
			onClose={onClose}
		>
			<p className="lead guidance">{operatorRoomLinksLead}</p>
			<LatePart what={title}>
				<OperatorRoomLinksForm row={row} title={title} acts={acts} />
			</LatePart>
		</Submodal>
	);
}
