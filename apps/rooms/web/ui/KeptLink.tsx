// A link this session keeps, drawn as the field that copies it.
//
// The text is read from the session when the field is drawn, so a field is
// first one of three things: on its way, refused, or here. The field stands
// from the start, so nothing around it moves when the link lands.

import { useLayoutEffect, useRef } from "react";
import { partTryAgain } from "../../lib/text/page.ts";
import { Button } from "./Button.tsx";
import { CopyField } from "./Copy.tsx";
import { focusUnplaced } from "./focus.ts";
import type { SessionFact } from "./session_fact.ts";
import { Said } from "./Said.tsx";

/** Asks for a refused `link` again. The button that asked leaves with the
 * refusal, so `heir` finds what takes the keyboard it held. */
export function useAskAgain(link: SessionFact, heir: () => HTMLElement | null | undefined): () => void {
	const asked = useRef(false);
	useLayoutEffect(() => {
		if (!asked.current || link.refused != null) return;
		asked.current = false;
		if (focusUnplaced()) heir()?.focus({ preventScroll: true });
	}, [link.refused]);
	return () => {
		asked.current = true;
		link.again();
	};
}

/** Why `link` could not be read, and the way to ask for it again. */
export function RefusedLink({ link, again }: { link: SessionFact; again: () => void }) {
	return (
		<>
			<Said kind="failure">{link.refused}</Said>
			<div className="actions">
				<Button variant="quiet" busy={link.reading} onClick={again}>{partTryAgain}</Button>
			</div>
		</>
	);
}

/** The field that copies `link`, and nothing where the session answered that
 * it keeps no text for one. `id` names the text once there is some. */
export function KeptLink({ link, id, label }: { link: SessionFact; id: string; label: string }) {
	const again = useAskAgain(link, () => document.getElementById(id)?.closest("button"));
	if (link.refused != null) return <RefusedLink link={link} again={again} />;
	if (link.none) return null;
	return <CopyField id={link.value == null ? undefined : id} text={link.value} label={label} />;
}
