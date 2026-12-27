// A page under a pane: the door to it on the pane, and the head it opens with.
//
// A pane that grows a second job gives it a page of its own rather than a
// longer scroll. The door is a launch row that opens as a whole, with how the
// page stands at its end, so a reader who only wants to know that need not go
// in. The head answers with the pane's name as the way back. Both take the
// address from the one table in `panes.ts`.

import { type ReactNode, useEffect, useRef } from "react";
import { Link, useLocation, useNavigationType } from "react-router";
import { prefetch } from "../chunks.ts";
import { Icon, type IconName } from "../icons.tsx";
import { opsAddress, type OpsPageFace, type OpsPaneFace } from "./panes.ts";

export function OpsDoor({ pane, page, icon, lead, standing, load }: {
	pane: OpsPaneFace;
	page: OpsPageFace;
	icon: IconName;
	/** What a reader goes there to do. */
	lead: string;
	/** How the page stands right now, as a tag. */
	standing?: ReactNode;
	/** The page's own chunk, fetched as the reader reaches for the door. */
	load: () => Promise<unknown>;
}) {
	const door = useRef<HTMLAnchorElement>(null);
	const back: unknown = useLocation().state;
	const arrival = useNavigationType();
	// The way back went with the page that drew it. A reader who took it stands
	// at the door they came in by, which also puts the door back on screen. A
	// reloaded page keeps the link's state without having taken the link.
	useEffect(() => {
		if (arrival === "PUSH" && back === page.path && document.activeElement === document.body) door.current?.focus();
	}, [arrival, back, page.path]);
	return (
		<Link
			ref={door}
			id={`${page.path}OpsDoor`}
			className="ops-door launch well"
			to={opsAddress(pane, page)}
			onPointerEnter={() => prefetch(load)}
			onFocus={() => prefetch(load)}
		>
			<span className="launch-mark" aria-hidden="true">
				<Icon name={icon} size={18} />
			</span>
			<span className="launch-copy">
				<span className="launch-title">
					<span>{page.label}</span>
					{standing}
				</span>
				<span className="hint guidance">{lead}</span>
			</span>
			<span className="ops-turn" aria-hidden="true" />
		</Link>
	);
}

export function OpsSubpageHead({ pane, page, standing, aside, children }: {
	pane: OpsPaneFace;
	page: OpsPageFace;
	standing?: ReactNode;
	/** A short fact about the whole page, such as when it was last read. */
	aside?: ReactNode;
	children?: ReactNode;
}) {
	const title = useRef<HTMLHeadingElement>(null);
	const arrival = useNavigationType();
	// The door went with the pane that drew it. Focus lost that way lands on the
	// page it opened, so a keyboard reader starts at its top. A page loaded or
	// reached by Back leaves focus where the browser put it.
	useEffect(() => {
		if (arrival === "PUSH" && document.activeElement === document.body) {
			title.current?.focus({ preventScroll: true });
		}
	}, [arrival]);
	return (
		<header className="ops-subpage-head">
			<Link id="opsBack" className="ops-back" to={opsAddress(pane)} state={page.path}>
				<span className="ops-turn" aria-hidden="true" />
				{pane.label}
			</Link>
			<div className="ops-subpage-title">
				<h2 ref={title} tabIndex={-1}>{page.label}</h2>
				{standing}
				{aside}
			</div>
			{children}
		</header>
	);
}
