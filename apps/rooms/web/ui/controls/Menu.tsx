// A menu that opens off a control, and the two rules a reader expects of one.
//
// The behaviour is the same wherever a menu appears (it closes when you press
// somewhere else or press Escape, it is walked with the arrows, and the first
// row has the keyboard when it opens) and it is the part that is easy to get
// subtly wrong twice. What differs between menus is where they sit and what is
// in them, so that stays with each of them.
//
// The roles are a promise about all of that: software that announces a menu
// tells its reader it is one, and a reader who is told so reaches for the
// arrows. Tab still leaves, as a reader who was not told will try.

import { createContext, type ReactNode, useContext, useEffect, useLayoutEffect, useRef, useState } from "react";
import { createPortal } from "react-dom";
import { Surface } from "../behavior/async_action.ts";
import { HiddenTab } from "../behavior/commitment.tsx";
import { useTopModalLayer } from "../behavior/modal.ts";
import { Icon, type IconName } from "./icons.tsx";

const HiddenMenuOwner = createContext<string | null>(null);

/** A responsive surface that stays mounted while `hidden`. It owns its menus
 * even when their portal is outside it, and a refusal its controls meet while
 * it is hidden becomes a notice. A tab's panel passes `onShow`, which selects
 * the tab when a question about words typed there is answered with keeping them. */
export function SurfaceScope(
	{ hidden, returnTo, onShow, children }: {
		hidden: boolean;
		returnTo: string;
		onShow?: () => void;
		children: ReactNode;
	},
) {
	return (
		<HiddenMenuOwner.Provider value={hidden ? returnTo : null}>
			<HiddenTab.Provider value={hidden ? onShow ?? null : null}>
				<Surface shown={!hidden}>{children}</Surface>
			</HiddenTab.Provider>
		</HiddenMenuOwner.Provider>
	);
}

/** Whether `event` closes an open menu. Escape is the menu's alone: the
 * same key closes a dialog the menu stands in and leaves a conversation, and
 * a reader closing a menu means the menu. Stopping it keeps it from the
 * page's listeners, and preventing it keeps it from the browser's close
 * request for the dialog. */
export function menuEscape(event: Pick<KeyboardEvent, "key" | "preventDefault" | "stopPropagation">): boolean {
	if (event.key !== "Escape") return false;
	event.stopPropagation();
	event.preventDefault();
	return true;
}

/** The control Tab leaves `menu` from, or Shift+Tab when `back`. */
function lastStop(menu: Element, back: boolean): Element | undefined {
	const stops = [
		...menu.querySelectorAll(":is(a[href], button, input, select, textarea):not(:disabled, [tabindex='-1'])"),
	];
	return stops.at(back ? 0 : -1);
}

/** A menu owns its open state. A list of suggestions uses a plain ref
 * because its field owns when the suggestions are offered. */
interface MenuBox {
	current: HTMLDivElement | null;
	dismiss?: () => void;
}

/** Open state and the wiring that closes it, for one menu.
 *
 * `holder` goes on the element that contains both the control and the menu, so
 * a press inside it, including on the control itself, is not "somewhere
 * else". `trigger` goes on the control, so Escape hands the keyboard back to
 * what a reader opened it with rather than dropping it at the top of the page.
 * `layer` goes to `MenuLayer`, which is where the menu itself ends up: it is
 * drawn somewhere else in the document, so "inside" is two places rather than
 * one and a press on a row would otherwise read as a press elsewhere and take
 * the row away before it could be pressed. */
export function useMenu({ dismissOnDragOut = false, tabFromTrigger = false }: {
	dismissOnDragOut?: boolean;
	/** Tab past a list of choices as one control. A menu with fields keeps its own
	 * tab stops, and Tab leaves it from the last of them. */
	tabFromTrigger?: boolean;
} = {}): {
	open: boolean;
	setOpen: (open: boolean | ((was: boolean) => boolean)) => void;
	holder: { current: HTMLDivElement | null };
	trigger: { current: HTMLButtonElement | null };
	layer: MenuBox;
} {
	const [open, setOpen] = useState(false);
	const holder = useRef<HTMLDivElement>(null);
	const trigger = useRef<HTMLButtonElement>(null);
	const [layer] = useState<MenuBox>(() => ({ current: null, dismiss: () => setOpen(false) }));
	useEffect(() => {
		if (!open) return;
		const inside = (at: Node | null) =>
			holder.current?.contains(at) === true || layer.current?.contains(at) === true;
		// A question asked over the menu is answered in its own dialog, so a press
		// or a key there leaves the menu as it was.
		const over = (at: EventTarget | null) => {
			const dialog = at instanceof Element ? at.closest("dialog[open]") : null;
			return dialog !== null && !dialog.contains(holder.current);
		};
		const outside = (event: MouseEvent) => {
			if (inside(event.target as Node) || over(event.target)) return;
			setOpen(false);
		};
		const release = (event: PointerEvent) => {
			if (event.pointerType !== "mouse" || event.button !== 0) return;
			if (inside(document.elementFromPoint(event.clientX, event.clientY))) return;
			if (document.activeElement === trigger.current) trigger.current?.blur();
			setOpen(false);
		};
		const key = (event: KeyboardEvent) => {
			if (over(event.target)) return;
			// The portal is at the end of the dialog. Start native Tab or
			// Shift+Tab at the trigger so the adjacent control receives focus.
			const leaving = event.key === "Tab" && layer.current?.contains(event.target as Node) &&
				(tabFromTrigger || event.target === lastStop(layer.current, event.shiftKey));
			if (!leaving && !menuEscape(event)) return;
			setOpen(false);
			trigger.current?.focus();
		};
		document.addEventListener("mousedown", outside);
		if (dismissOnDragOut) document.addEventListener("pointerup", release, true);
		document.addEventListener("keydown", key);
		return () => {
			document.removeEventListener("mousedown", outside);
			if (dismissOnDragOut) document.removeEventListener("pointerup", release, true);
			document.removeEventListener("keydown", key);
		};
	}, [open, dismissOnDragOut, tabFromTrigger, layer]);
	return { open, setOpen, holder, trigger, layer };
}

/** The layer a menu opens into, so nothing above it can cut it off.
 *
 * A menu hangs below the control that opened it and is routinely taller than
 * the card holding that control. Drawn in place, every such card would have
 * to promise never to clip. That is backwards: it makes a card's overflow depend
 * on what somebody put inside it. `popover` promotes an element to the browser's
 * top layer, above every ancestor's clipping and above an open dialog, and it
 * does so without moving the element in the document. So a press inside the
 * menu is still a press inside the holder, and closing on a press elsewhere
 * needs no second answer about where the menu went.
 *
 * What it costs is a containing block. The top layer is laid out against the
 * viewport, so a menu written as `top: calc(100% + 6px); right: 0` would resolve
 * those against the screen rather than against the control. This box is that
 * missing block: it stands exactly where the holder stands, so every menu keeps
 * saying where it sits in its own stylesheet and none of them had to be
 * rewritten in coordinates. It is kept over the holder while it is open,
 * because a page that scrolls under a menu would otherwise leave it behind.
 *
 * It passes presses through. The box covers the control that opened it, and a
 * layer that swallowed the second press would make a menu impossible to close
 * by pressing the same button again.
 *
 * `popover` rather than `position: fixed` alone, measured rather than assumed.
 * A fixed box already escapes an ancestor's `overflow: hidden`, so on a plain
 * card the two are indistinguishable: the first harness written for this
 * reported success for both and was therefore reporting nothing. What separates
 * them is an ancestor that creates a containing block: give one a `transform`
 * and the fixed box is clipped by it and lands at the wrong coordinates, while
 * the popover is unmoved. That is not a hypothetical here, because a card's
 * entrance animation is a transform, and a menu opened while one runs would be
 * the case nobody could reproduce afterwards. */
export function MenuLayer(
	{ holder, anchor, layer: box, owner, className, watchRow = false, direction, children }: {
		holder: { current: HTMLElement | null };
		/** The box the layer is measured against when that is not the holder,
		 * such as the section head over the sidebar's list. A press still has to
		 * land inside the holder. */
		anchor?: { current: HTMLElement | null };
		/** Peer controls can move the trigger without resizing it. */
		watchRow?: boolean;
		/** Some menus have a tighter boundary than the viewport. Read it
		 * alongside the anchor, before any style writes. */
		direction?: (host: HTMLElement) => (at: DOMRect) => { above: boolean; inward: boolean };
		layer: MenuBox;
		/** What this menu is, for the rules that place it. Drawn in the top
		 * layer, a menu sits inside none of the things that opened it (a message
		 * from somebody else, the rail's foot), so what it is has to travel with it rather than be read off its
		 * surroundings. */
		className?: string;
		/** The id of the panel this menu belongs to, for a surface that decides
		 * what to dismiss by asking which elements a press passed through. Drawn
		 * in the top layer, this menu is off that path, so it says whose it is
		 * and the panel can name it. Named rather than blanket, because two
		 * things can be open at once and a press in one menu is not a press
		 * inside every panel. */
		owner?: string;
		children: ReactNode;
	},
) {
	// Where it lands: the dialog on top when there is one, so an open modal's
	// inertness does not reach it, and the end of the document otherwise. It
	// stays there when a question opens over it, with its fields and their focus.
	const top = useTopModalLayer();
	const [host] = useState(top);
	// Only an open layer follows its owner. Toggling the rail should not
	// render the closed menu on every message in the log.
	const hiddenBy = useContext(HiddenMenuOwner);
	useLayoutEffect(() => {
		const layer = box.current;
		const host = anchor?.current ?? holder.current;
		if (layer === null || host === null) return;
		if (hiddenBy !== null && !host.closest("dialog[open]")) {
			if (layer.contains(document.activeElement)) {
				document.getElementById(hiddenBy)?.focus({ preventScroll: true });
			}
			layer.hidePopover();
			box.dismiss?.();
			return;
		}
		const chooseSide = direction?.(host);
		const root = document.documentElement;
		const place = () => {
			const at = host.getBoundingClientRect();
			// A box of no size is not a position. An element that has been hidden
			// or taken out of the document measures 0,0,0,0, and the observer below
			// reports exactly that as a resize, so believing it would send the menu
			// to the corner of the page. Keep the last place the host had instead.
			if (at.width === 0 && at.height === 0) return;
			const side = chooseSide?.(at);
			layer.style.setProperty("top", `${at.top}px`);
			layer.style.setProperty("left", `${at.left}px`);
			layer.style.setProperty("width", `${at.width}px`);
			layer.style.setProperty("height", `${at.height}px`);
			layer.style.setProperty("--anchor-left", `${at.left}px`);
			const top = Number(root.dataset.viewTop) || 0;
			const height = Number(root.dataset.viewHeight) || globalThis.innerHeight;
			const above = at.top - top;
			const below = top + height - at.bottom;
			layer.style.setProperty("--anchor-space", `${Math.max(above, below)}px`);
			layer.toggleAttribute("data-room-above", side?.above ?? above > below);
			layer.toggleAttribute("data-inward", side?.inward ?? false);
		};
		place();
		layer.showPopover();
		// Capture, because the scroll that moves the control is a scroll inside
		// some box on the way up rather than the document's own.
		const scrolled = (event: Event) => {
			// Scrolling the menu itself or another column cannot move its host.
			if (!(event.target instanceof Element) || event.target.contains(host)) place();
		};
		globalThis.addEventListener("scroll", scrolled, true);
		globalThis.addEventListener("resize", place);
		// A keyboard pan moves the shell without resizing the anchor. Measure
		// after the shell applies its visual viewport bounds.
		const viewport = new MutationObserver(place);
		viewport.observe(root, { attributeFilter: ["data-view-height", "data-view-top"] });
		const watching = new ResizeObserver(place);
		watching.observe(host);
		if (watchRow && host.parentElement != null) {
			watching.observe(host.parentElement);
			for (const sibling of host.parentElement.children) watching.observe(sibling);
		}
		return () => {
			globalThis.removeEventListener("scroll", scrolled, true);
			globalThis.removeEventListener("resize", place);
			viewport.disconnect();
			watching.disconnect();
		};
	}, [holder, anchor, box, host, hiddenBy, watchRow, direction]);
	// Rendered outside where it was written. The top layer settles what is drawn
	// over what, but not what a scroll reaches: a menu left inside the log is
	// still a row of that log to anything asking the page to bring it into view,
	// so scrolling to a menu row scrolled the conversation, which moved the
	// control, which moved the menu out from under the press that asked for it.
	//
	// Out of the scroller, but not out of an open dialog. A modal dialog makes
	// the whole document outside itself inert, and inert is not a paint rule: a
	// menu sent to the end of the document from inside a modal is drawn exactly
	// where it belongs, on top, and takes no press at all. `Toast` learned this
	// first and answers it the same way.
	return createPortal(
		<div
			className={className === undefined ? "menu-layer" : `menu-layer ${className}`}
			popover="manual"
			ref={box}
			data-menu-in={owner}
		>
			{children}
		</div>,
		host ?? document.body,
	);
}

/** The menu itself: the rows, walked with the arrows. `label` names it for a
 * screen reader when the control that opened it does not. */
export function MenuList(
	{ className, label, children }: { className: string; label?: string; children: ReactNode },
) {
	// A provider may change the choices while a reader walks them. Focus
	// belongs to the open menu. A newly mounted selection must not take it
	// from another row or from the away-reason field.
	const menu = useRef<HTMLDivElement>(null);
	const focused = useRef<HTMLElement | null>(undefined);
	useEffect(() => {
		const prior = focused.current;
		if (prior !== undefined && (prior == null || prior.isConnected || document.activeElement !== document.body)) {
			return;
		}
		const first = menu.current?.querySelector<HTMLButtonElement>("[data-menu-first]:enabled");
		first?.focus();
	});
	return (
		<div
			className={className}
			ref={menu}
			role="menu"
			aria-label={label}
			onFocus={(event) => {
				focused.current = event.target;
			}}
			onBlur={(event) => {
				if (event.relatedTarget != null && !event.currentTarget.contains(event.relatedTarget)) {
					focused.current = null;
				}
			}}
			onKeyDown={(event) => {
				const { key } = event;
				if (key !== "ArrowDown" && key !== "ArrowUp" && key !== "Home" && key !== "End") return;
				// The away-reason field owns its editing keys.
				if (event.target instanceof HTMLInputElement || event.target instanceof HTMLTextAreaElement) return;
				// Both row roles: a menu that performs actions and a menu that
				// chooses between states are walked the same way, and asking for
				// only the first left the arrows dead in the second.
				const rows = [
					...event.currentTarget.querySelectorAll<HTMLButtonElement>(
						":is([role=menuitem], [role=menuitemradio]):enabled",
					),
				];
				if (rows.length === 0) return;
				event.preventDefault();
				const at = rows.indexOf(document.activeElement as HTMLButtonElement);
				if (key === "Home") rows[0].focus();
				else if (key === "End") rows[rows.length - 1].focus();
				else if (key === "ArrowDown") rows[(at + 1) % rows.length].focus();
				else rows[at > 0 ? at - 1 : rows.length - 1].focus();
			}}
		>
			{children}
		</div>
	);
}

/** One row. `first` takes the keyboard as the menu opens, so the arrows have
 * somewhere to start. Exactly one row in a menu should ask for it.
 */
export function MenuRow(
	{ icon, className, first, marked, disabled, ariaDisabled, label, onPick, children }: {
		icon?: IconName;
		className: string;
		first?: boolean;
		/** The row's name for a screen reader, when its words leave part out. */
		label?: string;
		/** Whether this row is the answer in force, for a menu that is choosing
		 * between states rather than performing actions. */
		marked?: boolean;
		/** The row's act is already running. */
		disabled?: boolean;
		/** Unavailable while the row still owns menu focus. */
		ariaDisabled?: boolean;
		onPick: () => void;
		children: ReactNode;
	},
) {
	return (
		<button
			type="button"
			role={marked === undefined ? "menuitem" : "menuitemradio"}
			aria-checked={marked}
			aria-label={label}
			className={className}
			data-menu-first={first || undefined}
			disabled={disabled}
			aria-disabled={ariaDisabled || undefined}
			onClick={ariaDisabled ? undefined : onPick}
		>
			{icon !== undefined && <Icon name={icon} size={15} />}
			{
				/* A row that is choosing between states shows which one is in force,
			    and shows it in the same column whether or not this is the one: the
			    tick appearing and disappearing under the reader's eye would move
			    every word beside it. */
			}
			{marked !== undefined && (
				<span className="menu-mark" aria-hidden="true">
					{marked ? <Icon name="check" size={14} /> : null}
				</span>
			)}
			<span>{children}</span>
		</button>
	);
}
