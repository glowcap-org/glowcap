// The cards opened on a held access: managing it, or sharing from it. The
// Session tab's Share and the access list open them the same way.
import { useEffect, useEffectEvent, useState } from "react";
import { serverNeedLink } from "../../../lib/text/settings_panels.ts";
import { useServerGate } from "../hooks.ts";
import { useOpenModal } from "../behavior/modal.ts";
import { cardSubject } from "../session/managed/access/access_card.ts";
import { useManagedSession } from "../session/managed/context.tsx";
import type { HeldControl } from "../session/managed/access/held_control.ts";
import { publishesHere } from "./control_facts.ts";
import { SessionGrantEditModal } from "./SessionGrantEdit.tsx";
import { SessionIssueModal } from "./SessionIssue.tsx";

/** A card opened on a held access names the access by its row's id, so each
 * draw shows the access the owner holds there now. */
type HeldDoor = { readonly kind: "manage" | "issue"; readonly id: string };
type Door = HeldDoor | { readonly kind: "hold" };
/** What a press opens: a card on the access `control` holds, or the Hold card. */
export type Opening = { readonly kind: "manage" | "issue"; readonly control: HeldControl } | { readonly kind: "hold" };

/** Which card is up, kept apart from whether it is open so a closing card
 * keeps its subject while it leaves. Each opening is a fresh card, keyed by
 * `opening`. */
export function useAccessDoor() {
	const openModalFrom = useOpenModal();
	const serverGate = useServerGate();
	const [door, setDoor] = useState<Door | null>(null);
	const [opening, setOpening] = useState(0);
	/** The last opening that closed. */
	const [closed, setClosed] = useState(0);
	return {
		door,
		opening,
		open: closed < opening,
		go(event: { currentTarget: HTMLElement }, next: Opening) {
			// A new access that leads here works through this browser's Rooms
			// server, so the server comes first. A pasted management link is
			// judged by its own doors once it is pasted.
			if (next.kind === "issue" && publishesHere(next.control) && serverGate(serverNeedLink) == null) return;
			openModalFrom(event.currentTarget, () => {
				setDoor(next.kind === "hold" ? next : { kind: next.kind, id: next.control.id });
				setOpening((value) => value + 1);
			});
		},
		// A press can end after its card has closed, and must not take the next one.
		close: () => setClosed((last) => Math.max(last, opening)),
		// A new card may open before the previous one finishes leaving.
		release: () => setDoor((current) => current === door ? null : current),
	};
}

/** The card `door` opened, over the access `cardSubject` finds held under its
 * id at this draw. One the owner let go of, or that no longer describes its
 * access, draws nothing and closes its door. */
export function HeldCard({ door, open, onClose, onGone }: {
	door: HeldDoor;
	open: boolean;
	onClose(): void;
	/** Closes the door once its access is gone. */
	onGone(): void;
}) {
	const { management } = useManagedSession();
	const control = cardSubject(management, door.id);
	const gone = control == null;
	const leave = useEffectEvent(onGone);
	useEffect(() => {
		if (gone) leave();
	}, [gone]);
	if (control == null) return null;
	return door.kind === "manage"
		? <SessionGrantEditModal control={control} open={open} onClose={onClose} onExited={onGone} />
		: <SessionIssueModal control={control} open={open} onClose={onClose} onExited={onGone} />;
}
