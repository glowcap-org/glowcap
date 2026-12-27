// Where in Operations the reader stands, drawn in the topbar beside its title.
//
// Operations panes are real addresses, so their chooser is navigation rather
// than a segmented tab control. It stands in the header because the header is
// what names the page, and because nothing scrolls there: the way to another
// pane holds its place however long the pane under it runs.

import { useLayoutEffect, useMemo, useRef } from "react";
import { Link, useLocation, useNavigate } from "react-router";
import { useCommitments } from "../commitment.tsx";
import { loadOpsPane, prefetch } from "../chunks.ts";
import { useRoomsState } from "../hooks.ts";
import { landsHere } from "../lands_here.ts";
import { pace, still } from "../motion.ts";
import { opsAddressOf } from "./address.ts";
import type { OpsHeld } from "./capabilities.ts";
import { OPS_PANES, opsAddress, type OpsPaneFace, opsPlaceOf, paneCapsHeld } from "./panes.ts";

/** The panes this tab holds, or the one pane's name when there is nothing to
 * choose between. */
export function OpsPlace() {
	const at = opsAddressOf(useLocation().pathname);
	const held = useRoomsState((state) => state.opsHeld);
	const panes = useMemo(() => OPS_PANES.filter((face) => paneCapsHeld(face, held).length > 0), [held]);
	const place = at.on && at.segment !== null ? opsPlaceOf(at.segment, at.page) : null;
	if (panes.length > 1) {
		const selected = place !== null && panes.includes(place.pane) ? place.pane : null;
		return <OpsNav panes={panes} selected={selected} below={place?.page !== undefined} held={held} />;
	}
	return place && <span id="opsPaneName" className="ops-pane-name" data-arrival="fade">{place.pane.label}</span>;
}

interface Place {
	left: number;
	top: number;
	width: number;
}

/** The pane the mark is on, and its way there while it travels. */
interface Mark {
	on: HTMLElement;
	travel?: { from: Place; moving: Animation };
}

function placeOf(item: HTMLElement): Place {
	return { left: item.offsetLeft, top: item.offsetTop, width: item.offsetWidth };
}

/** Where the mark is drawn now, which is short of its pane while it travels. A
 * second press then turns it around from there. */
function drawnAt({ on, travel }: Mark): Place {
	const to = placeOf(on);
	const progress = travel?.moving.effect?.getComputedTiming().progress;
	if (travel === undefined || progress == null) return to;
	const between = (part: keyof Place) => travel.from[part] + (to[part] - travel.from[part]) * progress;
	return { left: between("left"), top: between("top"), width: between("width") };
}

function OpsNav(
	{ panes, selected, below, held }: {
		panes: readonly OpsPaneFace[];
		selected: OpsPaneFace | null;
		/** The address stands on a page under the selected pane. */
		below: boolean;
		held: OpsHeld;
	},
) {
	const commitments = useCommitments();
	const navigate = useNavigate();
	const thumb = useRef<HTMLSpanElement>(null);
	const stood = useRef<Mark | null>(null);
	// The mark is drawn in the pane it marks, so it needs no measuring to stay
	// there. It is measured once, to travel from where it was drawn.
	useLayoutEffect(() => {
		const was = stood.current;
		const on = thumb.current?.parentElement ?? null;
		if (on === was?.on) return;
		stood.current = on && { on };
		if (on === null || !was?.on.isConnected || still()) return;
		const from = drawnAt(was);
		const to = placeOf(on);
		const across = from.left - to.left;
		const moving = thumb.current?.animate([
			{ translate: `${across}px ${from.top - to.top}px`, width: `${from.width}px` },
			{ translate: "0 0", width: `${to.width}px` },
		], pace(across));
		stood.current = { on, travel: moving && { from, moving } };
	}, [selected]);
	const prefetchPane = (pane: OpsPaneFace) => {
		prefetch(() => loadOpsPane(pane.id));
		for (const cap of paneCapsHeld(pane, held)) prefetch(() => loadOpsPane(cap));
	};
	return (
		<nav
			id="opsNav"
			className="ops-nav"
			data-arrival="fade"
			data-count={String(panes.length)}
			aria-labelledby="operationsTitle"
		>
			{panes.map((pane) => (
				<Link
					key={pane.id}
					id={`${pane.id}OpsLink`}
					className={pane === selected ? "ops-nav-item here" : "ops-nav-item"}
					data-label={pane.label}
					to={opsAddress(pane)}
					aria-current={pane !== selected ? undefined : below ? "true" : "page"}
					onClick={(press) => {
						if (
							(pane === selected && !below) || !landsHere(press) ||
							!commitments.holds({ leaving: "page" })
						) return;
						press.preventDefault();
						commitments.request(() => navigate(opsAddress(pane)), { leaving: "page" });
					}}
					onPointerEnter={() => prefetchPane(pane)}
					onFocus={() => prefetchPane(pane)}
				>
					{pane === selected && <span ref={thumb} className="ops-nav-thumb" aria-hidden="true" />}
					{pane.label}
				</Link>
			))}
		</nav>
	);
}
