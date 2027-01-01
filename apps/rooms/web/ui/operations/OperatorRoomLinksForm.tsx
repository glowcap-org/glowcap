// One room's links in the operator's card: its manager link and its
// moderator link, each in its own well the way the room card's links tab
// lays them out. A link that stands is a copy field with what holding it
// means and the one quiet act that revokes it. A link that does not stand is
// the one act that issues it. The question a revoke asks stays in the well
// that raised it, and so does a refusal. A room an IRC bridge runs takes no
// manager link and only the bridge removes it, so its manager well says why
// and it has no Forget well.

import { type ReactNode } from "react";
import type { StewardshipView } from "../state/operations/capabilities.ts";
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
	operatorManagerLinkTitle,
	operatorManagerNoneHint,
	operatorManagerRevoke,
	operatorManagerRevokeEffect,
	operatorModeratorLinkTitle,
	operatorModeratorNoneHint,
	operatorModeratorRevoke,
	operatorModeratorRevokeEffect,
	operatorRevokeAsk,
} from "../../../lib/text/operator.ts";
import { managerLinkPower, moderatorLinkPower } from "../../../lib/text/room_authority.ts";
import { roomAuthorityToken } from "../rust/application.ts";
import { Button } from "../controls/Button.tsx";
import { CopyField } from "../controls/Copy.tsx";
import { useFocusHeir } from "../behavior/focus_heir.ts";
import type { OperatorActs } from "./operator_acts.tsx";
import { SectionTitle } from "./Section.tsx";
import { useSessionActs } from "../session/acts.ts";
import { listRow } from "./operator_choice.ts";
import { roomLinkKey, type RoomLinkKind } from "./OperatorRoomLinks.tsx";

/** One part of the card, titled over its own well. */
function Part({ kind, title, children }: { kind: string; title: string; children: ReactNode }) {
	const id = `operatorRoomLinks-${kind}`;
	return (
		<>
			<SectionTitle id={id}>{title}</SectionTitle>
			<div className="group well" role="group" aria-labelledby={id} data-part={kind}>{children}</div>
		</>
	);
}

export function OperatorRoomLinksForm(
	{ row, title, acts }: { row: StewardshipView; title: string; acts: OperatorActs },
) {
	const sessionActs = useSessionActs();
	const keyOf = (kind: RoomLinkKind) => roomLinkKey(kind, row);
	const forgetKey = keyOf("forget");
	const parts = [
		{
			kind: "manager" as const,
			title: operatorManagerLinkTitle,
			link: row.managerLink,
			held: managerLinkPower,
			none: operatorManagerNoneHint,
			issue: operatorIssueManager,
			copy: operatorCopyManager(title),
			effect: operatorManagerRevokeEffect,
			revoke: operatorManagerRevoke,
			give: () => sessionActs.giveRoomManager(row.name),
		},
		{
			kind: "moderator" as const,
			title: operatorModeratorLinkTitle,
			link: row.stewardLink,
			held: moderatorLinkPower,
			none: operatorModeratorNoneHint,
			issue: operatorIssueModerator,
			copy: operatorCopyModerator(title),
			effect: operatorModeratorRevokeEffect,
			revoke: operatorModeratorRevoke,
			give: () => sessionActs.giveRoomStewardship(row.name),
		},
	];
	// An issued link takes the place of the button that asked for it.
	const kept = useFocusHeir((kind: string) =>
		document.querySelector<HTMLElement>(`.operator-room-links [data-part="${kind}"] .copy-field`)
	);
	return (
		<>
			{parts.map((part) => {
				const { kind, link } = part;
				const key = keyOf(kind);
				return (
					<Part key={kind} kind={kind} title={part.title}>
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
											sessionActs.revokeRoomAuthority(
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
											onClick={() =>
												acts.run(key, {
													request: part.give,
													label: part.issue,
													about: title,
												})}
										>
											{acts.busy(key) ? operatorIssuing : part.issue}
										</Button>
									</div>
									{acts.refusal(key)}
								</>
							)}
					</Part>
				);
			})}
			{!row.bridged && (
				<Part kind="forget" title={operatorForgetRoomTitle}>
					<p className="hint guidance">{operatorForgetRoomHint}</p>
					<div className="actions">{acts.asker(forgetKey, operatorForgetRoomAsk)}</div>
					{acts.confirm(forgetKey, {
						say: operatorForgetRoomEffect,
						label: operatorForgetRoom,
						request: () =>
							sessionActs.retireOperatorRoom("stewardships", listRow("stewardships", row).args),
						about: title,
					})}
				</Part>
			)}
		</>
	);
}
