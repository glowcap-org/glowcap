// A link this session keeps, drawn as the field that copies it.
//
// The text is read from the session when the field is drawn, so a field is
// first one of three things: on its way, refused, or here. The field stands
// from the start, so nothing around it moves when the link lands.

import { useEffectEvent, useLayoutEffect, useRef } from "react";
import { CopyField } from "../controls/Copy.tsx";
import { focusUnplaced } from "../behavior/focus.ts";
import type { SessionFact } from "./session_fact.ts";
import { ReadRefused } from "../controls/ReadRefused.tsx";

/** Asks for a refused `link` again. The button that asked leaves with the
 * refusal, so `heir` finds what takes the keyboard it held. */
export function useAskAgain(link: SessionFact, heir: () => HTMLElement | null | undefined): () => void {
	const asked = useRef(false);
	const next = useEffectEvent(heir);
	useLayoutEffect(() => {
		if (!asked.current || link.refused != null) return;
		asked.current = false;
		if (focusUnplaced()) next()?.focus({ preventScroll: true });
	}, [link.refused]);
	return () => {
		asked.current = true;
		link.again();
	};
}

/** The field that copies `link`, and nothing where the session answered that
 * it keeps no text for one. `id` names the text once there is some. */
export function KeptLink({ link, id, label }: { link: SessionFact; id: string; label: string }) {
	const again = useAskAgain(link, () => document.getElementById(id)?.closest("button"));
	if (link.refused != null) return <ReadRefused why={link.refused} reading={link.reading} again={again} />;
	if (link.none) return null;
	return (
		<CopyField
			id={link.value == null ? undefined : id}
			text={link.value}
			reading={link.reading && link.value == null}
			label={label}
		/>
	);
}
