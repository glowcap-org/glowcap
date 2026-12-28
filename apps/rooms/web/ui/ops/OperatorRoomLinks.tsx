// The card over the Room authority list for one room: its manager link and
// its moderator link, each in its own well the way the room card's links tab
// lays them out. A link that stands is a copy field with what holding it
// means and the one quiet act that revokes it. A link that does not stand is
// the one act that issues it. The question a revoke asks stays in the well
// that raised it, and so does a refusal. A room an IRC bridge runs takes no
// manager link and only the bridge removes it, so its manager well says why
// and it has no Forget well.

import { Fragment, useEffect } from "react";
import type { StewardshipView } from "./capabilities.ts";
import {
	operatorBridgedManagerHint,
	operatorCopyManager,
	operatorCopyModerator,
	operatorForgetRoom,
	operatorForgetRoomAsk,
	operatorForgetRoomEffect,
	operatorForgetRoomHint,
	operatorForgetRoomTitle,
	operatorIssueManager,
	operatorIssueModerator,
	operatorIssuing,
	operatorManagerHeldHint,
	operatorManagerLinkTitle,
	operatorManagerNoneHint,
	operatorManagerRevoke,
	operatorManagerRevokeEffect,
	operatorModeratorHeldHint,
	operatorModeratorLinkTitle,
	operatorModeratorNoneHint,
	operatorModeratorRevoke,
	operatorModeratorRevokeEffect,
	operatorRevokeAsk,
	operatorRoomLinksCardTitle,
	operatorRoomLinksLead,
	operatorRoomNamed,
} from "../../../lib/text/operator.ts";
import { roomAuthorityToken } from "../application.ts";
import { Button } from "../Button.tsx";
import { CopyField } from "../Copy.tsx";
import { useFocusHeir } from "../focus_heir.ts";
import { Submodal } from "../Submodal.tsx";
import type { OperatorActs } from "./operator_acts.tsx";
import { SectionTitle } from "./Section.tsx";
import { useRoomsSession } from "../controller/session.ts";
import { choiceAct, listRow } from "./operator_choice.ts";

export function OperatorRoomLinksCard(
	{ row, open, onClose, acts }: {
		row: StewardshipView;
		open: boolean;
		onClose(): void;
		acts: OperatorActs;
	},
) {
	const session = useRoomsSession();
	const title = operatorRoomNamed(row.label, row.name);
	// Keep bearer material out of the DOM keys. The version dismisses a
	// stale question, and the publication token binds the send to its link.
	const keyFor = (part: string) => [part, row.version, row.name].join(":");
	const removal = choiceAct(listRow("stewardships", row));
	const forgetKey = "forget:" + JSON.stringify(removal);
	const keys = [keyFor("manager"), keyFor("moderator"), forgetKey];
	const parts = [
		{
			kind: "manager",
			title: operatorManagerLinkTitle,
			link: row.managerLink,
			held: operatorManagerHeldHint,
			none: operatorManagerNoneHint,
			issue: operatorIssueManager,
			copy: operatorCopyManager(title),
			effect: operatorManagerRevokeEffect,
			revoke: operatorManagerRevoke,
			give: () => session.giveRoomManager(row.name),
		},
		{
			kind: "moderator",
			title: operatorModeratorLinkTitle,
			link: row.stewardLink,
			held: operatorModeratorHeldHint,
			none: operatorModeratorNoneHint,
			issue: operatorIssueModerator,
			copy: operatorCopyModerator(title),
			effect: operatorModeratorRevokeEffect,
			revoke: operatorModeratorRevoke,
			give: () => session.giveRoomStewardship(row.name),
		},
	];
	// A question or a refusal belongs to the card that raised it, and closing
	// the card ends it, whether its reader closed it or its room left the
	// list. An act still running then answers as a notice.
	useEffect(() => {
		if (!open) acts.dismiss(keys);
	}, [open]);
	// An issued link takes the place of the button that asked for it.
	const kept = useFocusHeir((kind: string) =>
		document.querySelector<HTMLElement>(`.operator-room-links [data-part="${kind}"] .copy-field`)
	);
	return (
		<Submodal
			title={operatorRoomLinksCardTitle(title)}
			titleId="operatorRoomLinksTitle"
			className="operator-room-links"
			open={open}
			onClose={onClose}
		>
			<p className="lead guidance">{operatorRoomLinksLead}</p>
			{parts.map((part) => {
				const { kind, link } = part;
				const key = keyFor(kind);
				const titleId = `operatorRoomLinks-${kind}`;
				return (
					<Fragment key={kind}>
						<SectionTitle id={titleId}>{part.title}</SectionTitle>
						<div className="group well" role="group" aria-labelledby={titleId} data-part={kind}>
							{kind === "manager" && row.bridged
								? <p className="hint guidance">{operatorBridgedManagerHint}</p>
								: link !== null
								? (
									<>
										<CopyField text={link} label={part.copy} />
										<p className="hint guidance">{part.held}</p>
										<div className="actions">{acts.asker(key, operatorRevokeAsk)}</div>
										{acts.confirm(key, {
											say: part.effect,
											label: part.revoke,
											request: () =>
												session.revokeRoomAuthority(
													kind === "manager" ? "manager" : "steward",
													roomAuthorityToken(link),
												),
											about: title,
										})}
									</>
								)
								: (
									<>
										<p className="hint guidance">{part.none}</p>
										<div className="actions" {...kept.from(kind)}>
											<Button
												busy={acts.busy(key)}
												disabled={acts.locked}
												onClick={() => acts.run(key, part.give, part.issue, title)}
											>
												{acts.busy(key) ? operatorIssuing : part.issue}
											</Button>
										</div>
										{acts.refusal(key)}
									</>
								)}
						</div>
					</Fragment>
				);
			})}
			{!row.bridged && (
				<>
					<SectionTitle id="operatorRoomLinks-forget">{operatorForgetRoomTitle}</SectionTitle>
					<div
						className="group well"
						role="group"
						aria-labelledby="operatorRoomLinks-forget"
						data-part="forget"
					>
						<p className="hint guidance">{operatorForgetRoomHint}</p>
						<div className="actions">{acts.asker(forgetKey, operatorForgetRoomAsk)}</div>
						{acts.confirm(forgetKey, {
							say: operatorForgetRoomEffect,
							label: operatorForgetRoom,
							request: () => session.retireOperatorRoom("stewardships", removal),
							about: title,
						})}
					</div>
				</>
			)}
		</Submodal>
	);
}
