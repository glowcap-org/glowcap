// Where in Operations the reader stands, drawn in the topbar beside its title.
//
// Operations panes are real addresses, so their chooser is navigation rather
// than a segmented tab control. It stands in the header because the header is
// what names the page, and because nothing scrolls there: the way to another
// pane holds its place however long the pane under it runs. It loads with the
// Operations page, and the topbar keeps its row until it arrives.

import { Link, useLocation, useNavigate } from "react-router";
import { useCommitments } from "../commitment.tsx";
import { loadOpsPane, prefetch } from "../chunks.ts";
import { useRoomsState } from "../hooks.ts";
import { landsHere } from "../lands_here.ts";
import { opsAddressOf } from "./address.ts";
import { opsAddress, type OpsPaneFace, opsPlaceOf, paneCapsHeld, panesHeld } from "./panes.ts";

/** The panes this tab holds, or the one pane's name when there is nothing to
 * choose between. */
export function OpsPlace() {
	const commitments = useCommitments();
	const navigate = useNavigate();
	const held = useRoomsState((state) => state.opsHeld);
	const at = opsAddressOf(useLocation().pathname);
	const place = at.on && at.segment !== null ? opsPlaceOf(at.segment, at.page) : null;
	const panes = panesHeld(held);
	if (panes.length < 2) {
		return place && <span id="opsPaneName" className="ops-pane-name" data-arrival="fade">{place.pane.label}</span>;
	}
	const selected = panes.find((pane) => pane === place?.pane);
	// The address stands on a page under the selected pane.
	const below = place?.page !== undefined;
	// The directory pane lists what reads before what acts, and draws the one
	// that acts when both are held.
	const prefetchPane = (pane: OpsPaneFace) => {
		const cap = paneCapsHeld(pane, held).at(-1);
		if (cap != null) prefetch(() => loadOpsPane(cap));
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
					{pane.label}
				</Link>
			))}
			{selected && <span className="ops-nav-thumb" aria-hidden="true" />}
		</nav>
	);
}
