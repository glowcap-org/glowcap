// How a rail list makes room. A row that comes opens from nothing, one that
// goes closes the room it had, and one whose lines change grows or shrinks, so
// the rows under it travel with it.

import { fillIn, OPEN, still } from "../behavior/motion.ts";

/** What a row takes up in its list. */
interface Room {
	readonly height: number;
	readonly width: number;
	/** The margin under it. */
	readonly gap: number;
}

function roomOf(row: HTMLElement): Room {
	return { height: row.offsetHeight, width: row.offsetWidth, gap: parseFloat(getComputedStyle(row).marginBottom) };
}

/** The conversation a row names, without the marks beside its name. */
const named = (row: Element) => (row.querySelector(".rname-text") ?? row.querySelector(".rname"))?.textContent;

/** The filter answers each letter as it is typed, so rows follow it at once. */
const filtering = () => document.querySelector('#railFilter[aria-expanded="true"]') != null;

/** Animate `list`'s rows as they come, go and change height, until the returned
 * call. It draws over the rows React owns and changes none of them. */
export function animateRowHeights(list: HTMLUListElement | null): (() => void) | undefined {
	if (list == null) return;
	const rooms = new Map<HTMLElement, Room>();
	const sizing = new Map<HTMLElement, Animation>();
	/** A finished row, by the waiting row it replaces while both stand. */
	const replacing = new Map<HTMLElement, HTMLElement>();

	const size = (row: HTMLElement, from: number, to: number) => {
		sizing.get(row)?.cancel();
		if (Math.abs(from - to) < 1) return;
		// A growing row's words are laid out past its edge until it reaches them.
		const overflowY = from < to ? "clip" : "visible";
		const motion = row.animate([
			{ height: `${from}px`, overflowY, ...(from === 0 && { marginBottom: "0px", opacity: 0 }) },
			{ height: `${to}px`, overflowY },
		], OPEN);
		sizing.set(row, motion);
		motion.onfinish = () => sizing.delete(row);
	};

	/** Close the room `left` had above `next`, or at the end of the list. */
	const close = ({ height, gap }: Room, next: HTMLElement | null) => {
		if (height < 1) return;
		// Margins that meet are drawn as the larger, so one above `next` also
		// covers the gap of the row before it.
		const from = next == null
			? { paddingBottom: `${height + gap}px` }
			: { marginTop: `${height + gap + (next.previousElementSibling == null ? 0 : gap)}px` };
		(next ?? list).animate([{ ...from, offset: 0 }], { ...OPEN, composite: "add" });
	};

	const resized = new ResizeObserver((entries) => {
		// Starting a height animation changes layout. Measure the entire
		// batch before any row moves the ones below it.
		const changes: [HTMLElement, number, number][] = [];
		for (const { target: row } of entries) {
			if (!(row instanceof HTMLElement) || !row.isConnected || sizing.has(row)) continue;
			const before = rooms.get(row);
			const now = roomOf(row);
			rooms.set(row, now);
			// Rows that wrap because the rail changed width follow it at once.
			if (before != null && before.width === now.width && before.height !== now.height) {
				changes.push([row, before.height, now.height]);
			}
		}
		if (still()) return;
		for (const change of changes) size(...change);
	});
	const hold = (row: HTMLElement) => {
		rooms.set(row, roomOf(row));
		resized.observe(row);
	};
	const rowsIn = (nodes: Iterable<Node>) => [...nodes].filter((node) => node instanceof HTMLElement);
	rowsIn(list.children).forEach(hold);

	const changed = new MutationObserver((records) => {
		// A row that only changes its place is neither gone nor new.
		const gone = new Map<HTMLElement, Room>();
		const after = new Map<Node, Node | null>();
		for (const { removedNodes, nextSibling } of records) {
			for (const row of rowsIn(removedNodes)) {
				const room = rooms.get(row);
				if (room == null || row.isConnected) continue;
				gone.set(row, room);
				after.set(row, nextSibling);
				rooms.delete(row);
				sizing.delete(row);
				resized.unobserve(row);
			}
		}
		const come = rowsIn(list.children).filter((row) => !rooms.has(row));
		come.forEach(hold);
		if (still() || filtering()) return replacing.clear();
		// Rows with none to come in among are shown and do not move.
		if (come.length === list.children.length) {
			// getAnimations flushes pending style changes, including each fade.
			const fresh = come.filter((row) => row.getAnimations().length === 0);
			for (const row of fresh) fillIn(row);
			return;
		}
		for (const row of come) {
			const waiting = [...gone.keys(), ...rooms.keys()].find((other) =>
				other !== row && other.matches(".room-pending") && named(other) === named(row)
			);
			if (waiting != null) replacing.set(waiting, row);
			if (waiting == null || !gone.has(waiting)) size(row, 0, rooms.get(row)?.height ?? 0);
		}
		for (const [row, room] of gone) {
			// The finished row goes on from the height of the one that waited.
			const finished = replacing.get(row);
			replacing.delete(row);
			const height = finished == null ? undefined : rooms.get(finished)?.height;
			if (finished != null && height != null) {
				size(finished, room.height, height);
				continue;
			}
			let next = after.get(row) ?? null;
			while (next != null && !next.isConnected) next = after.get(next) ?? null;
			close(room, next instanceof HTMLElement ? next : null);
		}
	});
	changed.observe(list, { childList: true });
	return () => {
		changed.disconnect();
		resized.disconnect();
	};
}
