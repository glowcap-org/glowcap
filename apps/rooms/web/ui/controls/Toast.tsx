// Transient notices above every layer of the page, including a modal dialog.
//
// A refused invite, a rail that would not take a name, a copy the browser
// blocked. Anything that answers for a moment and then should get out of the way
// lands here rather than on a row in the rail, where a directory's own standing
// is said and stays until that directory says otherwise. Several may be up at
// once. A new one pushes the others down, and dismissing one lets them close the
// gap.
//
// A native modal makes the rest of the document inert, and the dialog itself
// covers the viewport, so a stack that lived beside it could paint above and
// still not take a press. While a modal is open the stack is a child of it,
// already in the top layer and in the tree that still accepts input. The
// stack keeps one place in React's tree for its whole life, and only the
// element that holds it moves between the dialog and the page, so a notice
// up when a dialog opens or closes keeps its time. Where the browser moves an
// element without removing it, the notice also keeps its focus, its hover,
// and its entrance where it was.

import * as state from "../state/all.ts";
import { memo, useCallback, useEffect, useLayoutEffect, useRef, useState } from "react";
import { createPortal } from "react-dom";
import { Icon, type IconName } from "./icons.tsx";
import { watchVisibility } from "../behavior/presentation.ts";
import { CopyButton } from "./Copy.tsx";
import { IconButton } from "./IconButton.tsx";
import { NoticeStay, type ToastKind, type ToastNotice, toastTime } from "../state/view/toast.ts";
import { useAppActs } from "../state/app_acts.ts";
import { useRoomsState, useRoomsStore } from "../state/use_state.ts";
import { useOpenModal, useTopModalLayer } from "../behavior/modal.ts";
import { move, still, TRAVEL } from "../behavior/motion.ts";
import { errorDetailTitle, needsErrorDetail } from "../../../lib/text/failure.ts";
import { copyError, noticesLabel, toastDismiss, toastShow } from "../../../lib/text/controls.ts";

// Covers the exit fade when its transition event is lost.
const TOAST_EXIT_FALLBACK_MS = 300;

const kindIcon: Record<ToastKind, IconName> = {
	success: "check",
	failure: "fail",
	warning: "warn",
};

/** The notice itself, without the stack or the timer. The catalog draws this
 * in place. The live stack wraps it with a slot that can leave. */
export function ToastCard(
	{ kind, text, raised, onDismiss, onExpand, cameFrom }: {
		kind: ToastKind;
		text: string;
		/** Changes with each repeat, which draws the words anew, so they are read
		 * out again. */
		raised?: number;
		onDismiss: () => void;
		/** Take this notice off before the error card opens, so the stack is not
		 * portaled into the card that just took its words. */
		onExpand?: () => void;
		/** Where the keyboard was before it came to this notice, if it can go
		 * back. The notice goes as its detail opens. */
		cameFrom?: () => HTMLElement | null;
	},
) {
	const app = useAppActs();
	const openModalFrom = useOpenModal();
	const expandable = needsErrorDetail(text);
	return (
		<div className="toast" data-kind={kind} role={kind === "failure" ? "alert" : "status"}>
			<span className="toast-mark" aria-hidden="true">
				<Icon name={kindIcon[kind]} size={16} />
			</span>
			{expandable
				? (
					<button
						type="button"
						className="toast-text toast-more"
						aria-haspopup="dialog"
						onClick={(event) =>
							openModalFrom(cameFrom?.() ?? event.currentTarget, () => {
								// The card first, so a new build never finds neither.
								app.showError({ title: errorDetailTitle(kind), text });
								onExpand?.();
							})}
					>
						<span key={raised} className="clamp said-clamp">{text}</span>
						<span className="clamp-show">{toastShow}</span>
					</button>
				)
				: <p key={raised} className="toast-text">{text}</p>}
			{kind === "failure" && <CopyButton text={text} label={copyError} size="small" variant="ghost" />}
			<IconButton
				className="toast-dismiss"
				icon="close"
				label={toastDismiss}
				size="small"
				variant="ghost"
				onClick={onDismiss}
			/>
		</div>
	);
}

/** The element the stack is drawn into, which moves into an open dialog. */
function stackHost(): HTMLDivElement {
	const host = document.createElement("div");
	host.className = "toasts-host";
	return host;
}

/** An element that moves a child in without removing it, which keeps the
 * child's focus, hover, and running animations. */
interface MovingParent extends Element {
	moveBefore(node: Node, child: Node | null): void;
}

function movesChildren(parent: Element): parent is MovingParent {
	return typeof Reflect.get(parent, "moveBefore") === "function";
}

/** Put `host` at the end of `parent`, moving it where the browser can and
 * removing and inserting it where it cannot. */
function moveInto(parent: Element, host: HTMLElement): void {
	if (host.isConnected && parent.isConnected && movesChildren(parent)) parent.moveBefore(host, null);
	else parent.append(host);
}

export const Toasts = memo(function Toasts() {
	const toasts = useRoomsState((state) => state.toasts);
	const store = useRoomsStore();
	const modal = useTopModalLayer();
	// The raise each leaving notice is leaving from. One raised again on its way
	// out has something to say, so it comes back.
	const [leaving, setLeaving] = useState<ReadonlyMap<number, number>>(() => new Map());

	useEffect(() => {
		setLeaving((was) => {
			const next = new Map(toasts.flatMap(({ id, raised }) => was.get(id) === raised ? [[id, raised]] : []));
			return next.size === was.size ? was : next;
		});
	}, [toasts]);

	const dismiss = useCallback((id: number, raised: number) => {
		setLeaving((was) => was.get(id) === raised ? was : new Map(was).set(id, raised));
	}, []);

	const gone = useCallback((id: number, raised: number) => {
		const standing = store.get().toasts.find((notice) => notice.id === id);
		if (standing?.raised === raised) state.dismissToast(store, id);
	}, [store]);

	const [host] = useState(() => typeof document === "undefined" ? null : stackHost());
	const anchor = useRef<HTMLDivElement>(null);
	useLayoutEffect(() => {
		if (host == null) return;
		return () => host.remove();
	}, [host]);
	useLayoutEffect(() => {
		const parent = modal ?? anchor.current;
		if (host != null && parent != null && host.parentNode !== parent) moveInto(parent, host);
	}, [host, modal]);

	const stack = (
		<div id="toasts" className="toasts" role="region" aria-label={noticesLabel}>
			{toasts.map((notice) => (
				<ToastSlot
					key={notice.id}
					notice={notice}
					leaving={leaving.get(notice.id) === notice.raised}
					onDismiss={dismiss}
					onGone={gone}
				/>
			))}
		</div>
	);

	// The render without a DOM draws the stack in place.
	if (host == null) return stack;
	return (
		<>
			<div ref={anchor} className="toasts-host" />
			{createPortal(stack, host)}
		</>
	);
});

function ToastSlot(
	{ notice, leaving, onDismiss, onGone }: {
		notice: ToastNotice;
		leaving: boolean;
		onDismiss: (id: number, raised: number) => void;
		onGone: (id: number, raised: number) => void;
	},
) {
	const store = useRoomsStore();
	const slot = useRef<HTMLDivElement>(null);
	const focusOrigin = useRef<HTMLElement | null>(null);
	// Whether it began to leave. One raised again on its way out takes its room
	// back and does not enter again.
	const [returned, setReturned] = useState(false);
	const [entered, setEntered] = useState(false);

	useLayoutEffect(() => {
		// Commit the collapsed, transparent style before the first frame opens it.
		slot.current?.getBoundingClientRect();
		const frame = requestAnimationFrame(() => setEntered(true));
		return () => cancelAnimationFrame(frame);
	}, []);

	useEffect(() => {
		if (leaving) return;
		const node = slot.current;
		// A notice raised behind another tab keeps its time for the return, and
		// one raised again under the pointer or the keyboard is still held.
		const holds: string[] = [];
		if (document.hidden) holds.push("hidden");
		// A touch screen leaves the last thing tapped hovered, with no pointer
		// left to move off it.
		if (node?.matches(":hover") && matchMedia("(hover: hover)").matches) holds.push("pointer");
		if (node?.contains(document.activeElement)) holds.push("focus");
		// Each raise gets the whole time.
		const stay = new NoticeStay(
			toastTime(notice.kind, notice.text),
			() => onDismiss(notice.id, notice.raised),
			holds,
		);
		const visibility = () => document.hidden ? stay.hold("hidden") : stay.resume("hidden");
		const unwatch = watchVisibility(true, visibility, document);
		const pointerIn = (event: PointerEvent) => {
			if (event.pointerType !== "touch") stay.hold("pointer");
		};
		const pointerOut = () => stay.resume("pointer");
		// A dialog removed under the pointer takes the notice drawn in it out from
		// there without a leave, so what the pointer meets next says it left.
		const pointerElsewhere = (event: PointerEvent) => {
			if (!node?.contains(event.target as Node | null)) stay.resume("pointer");
		};
		document.addEventListener("pointerover", pointerElsewhere);
		const focusIn = (event: FocusEvent) => {
			const previous = event.relatedTarget;
			if (!node?.contains(previous as Node | null)) {
				focusOrigin.current = previous instanceof HTMLElement ? previous : null;
			}
			stay.hold("focus");
		};
		const focusOut = (event: FocusEvent) => {
			if (node?.contains(event.relatedTarget as Node | null)) return;
			stay.resume("focus");
		};
		node?.addEventListener("pointerenter", pointerIn);
		node?.addEventListener("pointerleave", pointerOut);
		node?.addEventListener("focusin", focusIn);
		node?.addEventListener("focusout", focusOut);
		return () => {
			stay.stop();
			unwatch();
			document.removeEventListener("pointerover", pointerElsewhere);
			node?.removeEventListener("pointerenter", pointerIn);
			node?.removeEventListener("pointerleave", pointerOut);
			node?.removeEventListener("focusin", focusIn);
			node?.removeEventListener("focusout", focusOut);
		};
	}, [leaving, notice.id, notice.kind, notice.text, notice.raised, onDismiss]);

	// A leaving notice gives its room up at once and fades where it stands, while
	// the ones under it travel into the gap. One raised again takes the room back.
	// Only the drawing moves.
	const given = useRef(0);
	useLayoutEffect(() => {
		const node = slot.current;
		if (node == null || leaving === (given.current > 0)) return;
		const by = leaving ? node.offsetHeight : -given.current;
		given.current = leaving ? by : 0;
		node.style.marginBottom = leaving ? `${-by}px` : "";
		if (still()) return;
		for (let next = node.nextElementSibling; next != null; next = next.nextElementSibling) move(next, by, TRAVEL);
	}, [leaving]);

	useEffect(() => {
		if (!leaving) return;
		setReturned(true);
		const fallback = setTimeout(() => onGone(notice.id, notice.raised), TOAST_EXIT_FALLBACK_MS);
		return () => clearTimeout(fallback);
	}, [leaving, notice.id, notice.raised, onGone]);

	const cameFrom = () => {
		const origin = focusOrigin.current;
		return slot.current?.contains(document.activeElement) && origin?.isConnected &&
				origin.closest("dialog[open]") === slot.current.closest("dialog[open]") &&
				!origin.closest("[inert]") && origin.checkVisibility({ visibilityProperty: true }) &&
				!origin.matches(":disabled")
			? origin
			: null;
	};
	return (
		<div
			ref={slot}
			inert={leaving}
			className={leaving
				? "toast-slot is-leaving"
				: returned
				? "toast-slot is-returned"
				: entered
				? "toast-slot"
				: "toast-slot is-entering"}
			onTransitionEnd={(event) => {
				if (!(event.target instanceof Element) || !event.target.matches(".toast")) return;
				if (event.propertyName === "opacity" && leaving) onGone(notice.id, notice.raised);
			}}
		>
			<div className="toast-clip">
				<ToastCard
					kind={notice.kind}
					text={notice.text}
					raised={notice.raised}
					onDismiss={() => {
						cameFrom()?.focus({ preventScroll: true });
						onDismiss(notice.id, notice.raised);
					}}
					cameFrom={cameFrom}
					onExpand={() => state.dismissToast(store, notice.id)}
				/>
			</div>
		</div>
	);
}
