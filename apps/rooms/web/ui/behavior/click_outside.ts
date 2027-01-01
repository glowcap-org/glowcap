// Putting something away when a press lands outside it.
import { useEffect } from "react";

/** Put something away when a click lands outside it.
 *
 * `within` is a selector naming the thing and whatever opens it, and it is
 * containment rather than identity: the click usually lands on an
 * icon *inside* the toggle, so testing the target itself would close the panel
 * in the same click that opened it. */
export function useDismissOnClickOutside(
	open: boolean,
	within: string,
	close: () => void,
): void {
	useEffect(() => {
		if (!open) return;
		const dismiss = (e: MouseEvent) => {
			// Asked of the path the press was dispatched along, not of where its
			// target sits now. A handler that runs before this one can re-render
			// the pressed element out of the document, which a toggle swapping
			// its own icon does every time it is pressed, and a detached node has
			// no ancestors left to find. Reading its `closest` therefore called
			// such a press an outside one and dismissed whatever was open, which
			// is the opposite of what pressing a control inside means.
			const path = e.composedPath();
			const inside = path.some((node) => {
				if (!(node instanceof Element)) return false;
				if (node.matches(within)) return true;
				// A menu is drawn at the end of the document so that scrolling to
				// one of its rows cannot scroll the surface it belongs to out from
				// under it. That takes it off the path a press travels, so it
				// carries the name of what it belongs to and stands for it here.
				// Without this every such menu reads as somewhere else, and
				// pressing a row puts away the panel the row was acting on.
				const owner = node instanceof HTMLElement ? node.dataset.menuIn : undefined;
				return owner !== undefined && document.getElementById(owner)?.closest(within) != null;
			});
			if (!inside) close();
		};
		document.addEventListener("click", dismiss);
		return () => document.removeEventListener("click", dismiss);
	}, [open, within, close]);
}
