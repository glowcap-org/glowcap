// The lifecycle shared by every native modal in rooms.
//
// Presentation stays with the caller: Settings is a paper form and the media
// viewer is an edge-to-edge stage. Modality does not vary with presentation,
// so the browser owns it once here: `showModal` makes the covered application
// inert and contains focus, Escape and a press on the dim around the panel
// become the caller's close verb, and focus returns to the control that opened
// the layer. A form focuses its first field or tab. A layer that is only
// something to read or dismiss focuses Close.
//
// Dropping `[open]` in the same frame as the press would let a sheet animate
// in but never out. So the element stays mounted until the exit
// transition finishes (`useHeldModal`), and `close()` plus `allow-discrete`
// display/overlay is what the CSS reverse rides. `retain` keeps Settings in
// the tree while Help has the top layer, so the opener that opened Settings
// is still the one Escape returns to.

import { invariant } from "../../../lib/invariant.ts";
import {
	createContext,
	createElement,
	type ReactNode,
	type RefObject,
	useCallback,
	useContext,
	useEffect,
	useEffectEvent,
	useLayoutEffect,
	useRef,
	useState,
	useSyncExternalStore,
} from "react";
import { noSubscription } from "../state/subscription.ts";

interface ModalCoordinator {
	readonly nextOpener: RefObject<HTMLElement | null>;
	readonly deferredFocus: RefObject<HTMLElement | null>;
	takeOpener(): HTMLElement | null;
	deferFocus(target: HTMLElement | null): void;
	openFrom(opener: HTMLElement, open: () => void): void;
	/** A layer that left while open hands on the control that opened it, so
	 * the layer drawn in its place in the same commit (a lazy card replacing
	 * the card that said it was loading) returns focus there too. An opener
	 * already asked for wins, and one no layer takes lapses after the commit. */
	handOn(opener: HTMLElement): void;
	push(layer: HTMLDialogElement): void;
	drop(layer: HTMLDialogElement): void;
	top(): HTMLDialogElement | null;
	subscribe(changed: () => void): () => void;
}

const ModalContext = createContext<ModalCoordinator | null>(null);

function useModalCoordinator(): ModalCoordinator {
	const coordinator = useContext(ModalContext);
	invariant(coordinator != null, "a Rooms modal was rendered outside its provider");
	return coordinator;
}

/** The modal/focus owner of one rendered Rooms application. Native dialogs
 * are a stack by show order, which is runtime state rather than DOM order. */
export function modalCoordinator(): ModalCoordinator & { clear(): void } {
	const nextOpener: { current: HTMLElement | null } = { current: null };
	const deferredFocus: { current: HTMLElement | null } = { current: null };
	const stack: HTMLDialogElement[] = [];
	const listeners = new Set<() => void>();
	const changed = () => listeners.forEach((listener) => listener());
	return {
		nextOpener,
		deferredFocus,
		takeOpener() {
			const requested = nextOpener.current;
			nextOpener.current = null;
			return requested;
		},
		deferFocus(target) {
			deferredFocus.current = target;
		},
		openFrom: (opener, open) => {
			nextOpener.current = opener;
			try {
				open();
			} catch (error) {
				nextOpener.current = null;
				throw error;
			}
		},
		handOn: (opener) => {
			if (nextOpener.current != null || !opener.isConnected) return;
			nextOpener.current = opener;
			queueMicrotask(() => {
				if (nextOpener.current === opener) nextOpener.current = null;
			});
		},
		push: (layer) => {
			const prior = stack.indexOf(layer);
			if (prior >= 0) stack.splice(prior, 1);
			stack.push(layer);
			changed();
		},
		drop: (layer) => {
			const prior = stack.indexOf(layer);
			if (prior >= 0) stack.splice(prior, 1);
			changed();
		},
		top: () => {
			while (stack.length > 0) {
				const layer = stack[stack.length - 1];
				if (layer?.isConnected && layer.open && !layer.inert) return layer;
				stack.pop();
			}
			return null;
		},
		subscribe: (listener) => {
			listeners.add(listener);
			return () => listeners.delete(listener);
		},
		clear: () => {
			nextOpener.current = null;
			deferredFocus.current = null;
			stack.length = 0;
			listeners.clear();
		},
	};
}

/** One modal coordinator per rendered Rooms application. */
export function ModalProvider({ children }: { children: ReactNode }) {
	const [coordinator] = useState(modalCoordinator);
	useEffect(() => () => coordinator.clear(), [coordinator]);
	return createElement(ModalContext.Provider, { value: coordinator }, children);
}

/** Open a nested modal with the exact control focus must return to. */
export function useOpenModal(): ModalCoordinator["openFrom"] {
	return useModalCoordinator().openFrom;
}

export function useTopModalLayer(): HTMLDialogElement | null {
	const coordinator = useModalCoordinator();
	return useSyncExternalStore(coordinator.subscribe, coordinator.top, () => null);
}

/** The end of the document, where a card drawn over the page is placed, or
 * null in a render with no document, which draws the card in place. */
export function usePageEnd(): HTMLElement | null {
	return useSyncExternalStore(noSubscription, () => document.body, () => null);
}

/** What a card last held, which it goes on showing while it closes. */
export function useLast<T>(value: T | null): T | null {
	// Callers pass stable snapshots. React discards a speculative update
	// if the incoming view suspends before it commits.
	const [last, setLast] = useState(() => value);
	if (value != null && !Object.is(value, last)) setLast(() => value);
	return value ?? last;
}

/** Keep a modal's tree mounted through its close transition. `retain` keeps it
 * mounted while another dialog has the top layer (Help over Settings). */
export function useHeldModal(open: boolean, retain = false): {
	held: boolean;
	onExited: () => void;
} {
	const [holding, setHolding] = useState(open);
	useLayoutEffect(() => {
		if (open || retain) setHolding(true);
	}, [open, retain]);
	const onExited = useCallback(() => setHolding(false), []);
	return { held: open || retain || holding, onExited };
}

export function useModalDialog(
	dialog: RefObject<HTMLDialogElement | null>,
	dismiss: () => void,
	initialFocus: RefObject<HTMLElement | null> | undefined,
	open: boolean,
	onExited: () => void,
	retain = false,
): void {
	const coordinator = useModalCoordinator();
	const requestDismiss = useEffectEvent(dismiss);
	const exited = useEffectEvent(onExited);
	const openerRef = useRef<HTMLElement | null>(null);
	const openerIdRef = useRef("");
	// The section and the card the opener stood in, nearest first, for when the
	// opener left while the card was open (forgetting a room takes its row
	// away, a command that ends leaves the list it was opened from): focus
	// stays near where the reader was rather than falling to the page. A
	// section the leaving took out of view is passed over for the card.
	const fallbackRef = useRef<readonly HTMLElement[]>([]);
	// A layer that leaves the tree while open, as a loading card does when the
	// card it stood for arrives, hands its opener on. One that closed first
	// already gave focus back and holds none. Notices drawn in the layer return
	// to the page once it is no longer the top one.
	useLayoutEffect(() => () => {
		if (dialog.current != null) coordinator.drop(dialog.current);
		const opener = openerRef.current;
		if (opener != null) coordinator.handOn(opener);
	}, [coordinator, dialog]);

	useLayoutEffect(() => {
		const layer = dialog.current;
		if (layer === null) return;
		if (open) {
			if (openerRef.current == null || !openerRef.current.isConnected) {
				const requested = coordinator.takeOpener();
				if (requested?.isConnected || (requested?.id && document.getElementById(requested.id) != null)) {
					openerRef.current = requested;
				} else {
					openerRef.current = document.activeElement instanceof HTMLElement ? document.activeElement : null;
				}
				const opener = openerRef.current;
				openerIdRef.current = opener?.id ?? "";
				// A session chip can disappear while its record stays open.
				// Return its reader to the field the chip stood beside.
				const field = opener?.closest("form")?.querySelector<HTMLElement>(".composer-input textarea");
				fallbackRef.current = [field, opener?.closest("section"), opener?.closest("dialog")].filter(
					(place) => place != null,
				);
			}
			const cancel = (event: Event) => {
				if (!event.cancelable) {
					focused = document.activeElement;
					return;
				}
				event.preventDefault();
				requestDismiss();
			};
			// A browser lets a page hold off one Escape for each thing the reader
			// does, then closes the layer whatever the page says. Its owner has not
			// closed it, and may be waiting on a save or about to ask. So the layer
			// comes back where the reader was, and then hears the dismissal.
			let focused: Element | null = null;
			const closed = () => {
				if (layer.open) return;
				layer.showModal();
				coordinator.push(layer);
				if (focused instanceof HTMLElement && layer.contains(focused)) focused.focus();
				else initialFocus?.current?.focus();
				focused = null;
				requestDismiss();
			};
			// Pressing the dim around a card closes it. A click's target is the
			// nearest ancestor its press and its release have in common, and
			// for a drag out of the card that is the dialog itself, which is
			// the same target the dim reports. So selecting a line in a modal
			// and letting go past its edge read as a press on the dim and shut
			// the card, taking the reader's place with it. That gesture means
			// nothing by leaving the card, so both ends of it have to land on
			// the dim before the click between them counts as one.
			let pressedDim = false;
			const press = (event: PointerEvent) => {
				pressedDim = event.target === layer;
			};
			const release = (event: PointerEvent) => {
				pressedDim = pressedDim && event.target === layer;
			};
			const backdrop = (event: MouseEvent) => {
				const onDim = pressedDim && event.target === layer;
				pressedDim = false;
				if (onDim) requestDismiss();
			};
			layer.addEventListener("cancel", cancel);
			layer.addEventListener("close", closed);
			layer.addEventListener("pointerdown", press);
			layer.addEventListener("pointerup", release);
			layer.addEventListener("click", backdrop);
			layer.toggleAttribute("inert", false);
			if (!layer.open) layer.showModal();
			coordinator.push(layer);
			const deferred = coordinator.deferredFocus.current;
			if (deferred !== null && !deferred.isConnected) coordinator.deferFocus(null);
			if (deferred !== null && deferred.isConnected && layer.contains(deferred)) {
				deferred.focus();
				if (document.activeElement === deferred) coordinator.deferFocus(null);
			} else {
				initialFocus?.current?.focus();
			}
			return () => {
				layer.removeEventListener("cancel", cancel);
				layer.removeEventListener("close", closed);
				layer.removeEventListener("pointerdown", press);
				layer.removeEventListener("pointerup", release);
				layer.removeEventListener("click", backdrop);
			};
		}
		const restore = () => {
			const opener = openerRef.current;
			// A replacement for the same control can outlive its element. A
			// deferred image can load and the Settings gear can change headers.
			const replacement = openerIdRef.current ? document.getElementById(openerIdRef.current) : null;
			const available = (place: HTMLElement) =>
				place.isConnected && place.checkVisibility({ visibilityProperty: true }) &&
				!place.closest("[inert]") && !place.matches(":disabled");
			const fallback = fallbackRef.current.find((place) => available(place));
			const toggleId = opener?.closest(".roster-slot")
				? "membersToggle"
				: opener?.closest("#roomsRail")
				? "roomsRailToggle"
				: null;
			const toggle = toggleId === null ? null : document.getElementById(toggleId);
			openerRef.current = null;
			openerIdRef.current = "";
			fallbackRef.current = [];
			const candidates = [replacement, opener];
			const current = candidates.find((place) => place != null && available(place));
			// The underlying dialog may still be closed. Keep its opener so
			// deferred focus can restore it when that dialog returns.
			const deferred = candidates.find((place) =>
				place?.isConnected && !place.matches(":disabled") && place.closest("dialog:not([open])") != null
			);
			// A card that closed under this layer in the same step could not give
			// focus back while this one was up. Its opener outlives this one's.
			const waiting = coordinator.deferredFocus.current;
			const owed = waiting != null && available(waiting) ? waiting : null;
			const target = current ?? owed ?? deferred ?? (toggle != null && available(toggle) ? toggle : fallback);
			if (target == null) return;
			if (target === fallback && target.tabIndex < 0 && !target.hasAttribute("tabindex")) target.tabIndex = -1;
			target.focus();
			coordinator.deferFocus(document.activeElement === target ? null : target);
		};
		if (retain) {
			layer.toggleAttribute("inert", true);
			if (layer.open) layer.close();
			coordinator.drop(layer);
			return;
		}
		if (!layer.open) {
			layer.toggleAttribute("inert", true);
			coordinator.drop(layer);
			restore();
			exited();
			return;
		}
		let finished = false;
		const finish = (event?: Event) => {
			if (finished) return;
			if (event != null && event.target !== layer) return;
			if (
				event instanceof TransitionEvent &&
				event.propertyName !== "opacity" &&
				event.propertyName !== "overlay"
			) return;
			finished = true;
			clearTimeout(failsafe);
			layer.removeEventListener("transitionend", finish);
			if (layer.open) layer.close();
			coordinator.drop(layer);
			exited();
		};
		layer.addEventListener("transitionend", finish);
		layer.toggleAttribute("inert", true);
		layer.close();
		coordinator.drop(layer);
		// Return focus as modality ends. Transition cleanup can run after the
		// reader has started typing elsewhere and must never take it back.
		restore();
		const failsafe = setTimeout(() => finish(), 280);
		return () => {
			clearTimeout(failsafe);
			layer.removeEventListener("transitionend", finish);
			if (!finished) {
				if (layer.open) layer.close();
				coordinator.drop(layer);
				exited();
			}
		};
	}, [coordinator, dialog, initialFocus, open, retain]);
}
