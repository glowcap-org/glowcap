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

import * as store from "./store.ts";
import { memo, useCallback, useEffect, useLayoutEffect, useRef, useState } from "react";
import { createPortal } from "react-dom";
import { Icon, type IconName } from "./icons.tsx";
import { IconButton } from "./IconButton.tsx";
import { type ToastKind, type ToastNotice, toastTime } from "./toast.ts";
import { useRoomsBrowser } from "./controller/browser.ts";
import { useRoomsProjection } from "./hooks.ts";
import { useOpenModal, useTopModalLayer } from "./modal.ts";
import { errorDetailTitle, needsErrorDetail } from "./error_text.ts";
import { noticesLabel, toastDismiss, toastShow } from "../../lib/text/controls.ts";

// Covers the exit fade and stack collapse when their transition event is lost.
const TOAST_EXIT_FALLBACK_MS = 450;

const kindIcon: Record<ToastKind, IconName> = {
	success: "check",
	failure: "fail",
	warning: "warn",
};

/** The notice itself, without the stack or the timer. The catalog draws this
 * in place. The live stack wraps it with a slot that can leave. */
export function ToastCard(
	{ kind, text, onDismiss, onExpand }: {
		kind: ToastKind;
		text: string;
		onDismiss?: () => void;
		/** Take this notice off before the error card opens, so the stack is not
		 * portaled into the card that just took its words. */
		onExpand?: () => void;
	},
) {
	const browser = useRoomsBrowser();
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
							openModalFrom(event.currentTarget, () => {
								onExpand?.();
								browser.showError({ title: errorDetailTitle(kind), text });
							})}
					>
						<span className="clamp said-clamp">{text}</span>
						<span className="clamp-show">{toastShow}</span>
					</button>
				)
				: <p className="toast-text">{text}</p>}
			{onDismiss !== undefined && (
				<IconButton
					className="toast-dismiss"
					icon="close"
					label={toastDismiss}
					size="small"
					variant="ghost"
					onClick={onDismiss}
				/>
			)}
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

export const Toasts = memo(function Toasts({ toasts }: { toasts: readonly ToastNotice[] }) {
	const projection = useRoomsProjection();
	const modal = useTopModalLayer();
	const [leaving, setLeaving] = useState<ReadonlySet<number>>(() => new Set());

	useEffect(() => {
		setLeaving((was) => {
			const live = new Set(toasts.map((notice) => notice.id));
			let changed = false;
			const next = new Set<number>();
			for (const id of was) {
				if (live.has(id)) next.add(id);
				else changed = true;
			}
			return changed ? next : was;
		});
	}, [toasts]);

	const dismiss = useCallback((id: number) => {
		setLeaving((was) => {
			if (was.has(id)) return was;
			const next = new Set(was);
			next.add(id);
			return next;
		});
	}, []);

	const gone = useCallback((id: number) => {
		store.dismissToast(projection, id);
		setLeaving((was) => {
			if (!was.has(id)) return was;
			const next = new Set(was);
			next.delete(id);
			return next;
		});
	}, [projection]);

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
					leaving={leaving.has(notice.id)}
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
		onDismiss: (id: number) => void;
		onGone: (id: number) => void;
	},
) {
	const projection = useRoomsProjection();
	const slot = useRef<HTMLDivElement>(null);
	const remaining = useRef(toastTime(notice.kind, notice.text));
	const deadline = useRef(0);
	const armed = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
	const holds = useRef(new Set<string>());
	const focusOrigin = useRef<HTMLElement | null>(null);
	const [entered, setEntered] = useState(false);

	useLayoutEffect(() => {
		// Commit the collapsed, transparent style before the first frame opens it.
		slot.current?.getBoundingClientRect();
		const frame = requestAnimationFrame(() => setEntered(true));
		return () => cancelAnimationFrame(frame);
	}, []);

	useEffect(() => {
		if (leaving) {
			clearTimeout(armed.current);
			return;
		}
		const arm = () => {
			clearTimeout(armed.current);
			deadline.current = Date.now() + remaining.current;
			armed.current = setTimeout(() => onDismiss(notice.id), remaining.current);
		};
		arm();
		const hold = (reason: string) => {
			if (holds.current.has(reason)) return;
			holds.current.add(reason);
			if (holds.current.size === 1) {
				clearTimeout(armed.current);
				remaining.current = Math.max(0, deadline.current - Date.now());
			}
		};
		const resume = (reason: string) => {
			if (!holds.current.delete(reason)) return;
			if (holds.current.size === 0) arm();
		};
		// A notice raised behind another tab keeps its time for the return.
		const visibility = () => document.hidden ? hold("hidden") : resume("hidden");
		visibility();
		document.addEventListener("visibilitychange", visibility);
		const node = slot.current;
		const pointerIn = () => hold("pointer");
		const pointerOut = () => resume("pointer");
		const focusIn = (event: FocusEvent) => {
			const previous = event.relatedTarget;
			if (!node?.contains(previous as Node | null)) {
				focusOrigin.current = previous instanceof HTMLElement ? previous : null;
			}
			hold("focus");
		};
		const focusOut = (event: FocusEvent) => {
			if (node?.contains(event.relatedTarget as Node | null)) return;
			resume("focus");
		};
		node?.addEventListener("pointerenter", pointerIn);
		node?.addEventListener("pointerleave", pointerOut);
		node?.addEventListener("focusin", focusIn);
		node?.addEventListener("focusout", focusOut);
		return () => {
			clearTimeout(armed.current);
			document.removeEventListener("visibilitychange", visibility);
			node?.removeEventListener("pointerenter", pointerIn);
			node?.removeEventListener("pointerleave", pointerOut);
			node?.removeEventListener("focusin", focusIn);
			node?.removeEventListener("focusout", focusOut);
		};
	}, [leaving, notice.id, onDismiss]);

	useEffect(() => {
		if (!leaving) return;
		const fallback = setTimeout(() => onGone(notice.id), TOAST_EXIT_FALLBACK_MS);
		return () => clearTimeout(fallback);
	}, [leaving, notice.id, onGone]);

	return (
		<div
			ref={slot}
			inert={leaving}
			className={leaving ? "toast-slot is-leaving" : entered ? "toast-slot" : "toast-slot is-entering"}
			onTransitionEnd={(event) => {
				if (event.target !== slot.current) return;
				if (event.propertyName !== "grid-template-rows") return;
				if (leaving) onGone(notice.id);
			}}
		>
			<div className="toast-clip">
				<ToastCard
					kind={notice.kind}
					text={notice.text}
					onDismiss={() => {
						const origin = focusOrigin.current;
						if (
							slot.current?.contains(document.activeElement) && origin?.isConnected &&
							origin.closest("dialog[open]") === slot.current.closest("dialog[open]") &&
							!origin.closest("[inert]") && origin.checkVisibility({ visibilityProperty: true }) &&
							!origin.matches(":disabled")
						) {
							origin.focus({ preventScroll: true });
						}
						onDismiss(notice.id);
					}}
					onExpand={() => store.dismissToast(projection, notice.id)}
				/>
			</div>
		</div>
	);
}
