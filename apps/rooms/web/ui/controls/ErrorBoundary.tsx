// What the page does when a render throws.
//
// One wraps the whole page, so the worst case is a card explaining itself rather
// than a white page. The others wrap each pane that draws text other people sent,
// which is the rule rather than a number: a line, a nick, or a room name that
// somehow cannot be drawn takes down the pane it is in and nothing else, and the
// rest of the page stays up. That is the same posture the rest of the project
// takes, failing closed at the layer that owns the failure.
//
// Neither of them stops the peer. The CapTP session is not owned by React and
// does not live in this tree, so messages keep arriving and the store keeps
// taking them while a boundary is showing. Recovering re-reads the state that
// accumulated meanwhile.

import { Component, type ErrorInfo, type ReactNode, useEffect, useRef } from "react";
import { coveringReload, handOffNow } from "../browser/opening_screen.ts";
import { Button } from "./Button.tsx";
import { forgetFailedLoads, forgetLostLoad, lostLoad, watchForgotten } from "../behavior/lazy.ts";
import { focusUnplaced } from "../behavior/focus.ts";
import { Said } from "./Said.tsx";
import { crashPartTitle, partNotLoaded, partSessionKept, partTryAgain, partWentWrong } from "../../../lib/text/page.ts";

interface Props {
	/** What this boundary protects, in words a reader would use. */
	part: string;
	/** What the part is showing, when it shows one thing after another. A
	 * failure belongs to the one it happened over. */
	over?: string | null;
	fallback?: (card: ReactNode) => ReactNode;
	children: ReactNode;
}

interface Boundary {
	failed: Error | null;
	/** What the boundary stood over when it last drew. */
	part: string;
	over: string | null | undefined;
}

/** The place whose card had the keyboard when its reader tried again, until
 * a card there answers them or they put the keyboard somewhere. Several
 * places can carry one part's name, so a place is its owner and not its name. */
let retried: object | null = null;
function forgetRetried(): void {
	retried = null;
}

/** The card a boundary puts up in place of the part it was protecting. One
 * that answers a reader who tried again from the card before it takes the
 * keyboard that card held. */
export function CrashCard(
	{ part, place, message, onRetry }: {
		part: string;
		/** What outlives this card and draws the next one in the same place.
		 * A card that is not asked again in place has none. */
		place?: object;
		message: string;
		onRetry: () => void;
	},
) {
	const card = useRef<HTMLDivElement>(null);
	const retry = useRef<HTMLButtonElement>(null);
	useEffect(() => {
		if (place == null || retried !== place) return;
		forgetRetried();
		if (focusUnplaced()) retry.current?.focus();
	}, [place]);
	const again = () => {
		if (place != null && card.current?.contains(document.activeElement) === true) {
			retried = place;
			document.addEventListener("focusin", forgetRetried, { once: true });
		}
		onRetry();
	};
	return (
		<div className="crash" data-arrival="rise" role="alert" ref={card}>
			<h2>{crashPartTitle(part)}</h2>
			<Said kind="failure">{message}</Said>
			<p>{partSessionKept}</p>
			<Button ref={retry} variant="quiet" onClick={again}>{partTryAgain}</Button>
		</div>
	);
}

export class ErrorBoundary extends Component<Props, Boundary> {
	override state: Boundary = { failed: null, part: this.props.part, over: this.props.over };

	/** Stops watching for lost downloads being asked for again. */
	private unwatch = () => {};

	/** One download can be missing from several parts. When a reader asks for
	 * it again from any card, every part it is missing from is drawn again. */
	override componentDidMount() {
		this.unwatch = watchForgotten(() => {
			if (this.state.failed !== null && lostLoad(this.state.failed)) this.setState({ failed: null });
		});
	}

	override componentWillUnmount() {
		this.unwatch();
		if (this.state.failed !== null) forgetLostLoad(this.state.failed);
	}

	static getDerivedStateFromError(failed: Error): Pick<Boundary, "failed"> {
		return { failed };
	}

	/** A failure belongs to the part it happened in. When the boundary comes
	 * to stand over another part, or the part shows something else, that is
	 * drawn in the same commit, so whoever places it finds it there. A failure
	 * it then throws is caught as its own. */
	static getDerivedStateFromProps({ part, over }: Props, held: Boundary): Partial<Boundary> | null {
		return held.part === part && held.over === over ? null : { failed: null, part, over };
	}

	override componentDidCatch(failed: Error, info: ErrorInfo) {
		if (coveringReload()) return;
		console.error(
			`rooms: the ${this.props.part} ran into a problem:`,
			failed,
			info.componentStack,
		);
		// The card below is for a reader, so it has to be one a reader can see.
		// On a load where the peer has not answered yet, the opening screen is
		// still over the page, and it would sit on top of that card waiting for a
		// session that may never open.
		handOffNow();
	}

	override render() {
		const { failed } = this.state;
		if (!failed) return this.props.children;
		if (coveringReload()) return null;
		// A part whose chunk never arrived is asked for again, not drawn from the
		// failure it kept.
		const reset = () => {
			forgetFailedLoads();
			this.setState({ failed: null });
		};
		const card = (
			<CrashCard
				part={this.props.part}
				place={this}
				message={lostLoad(failed) ? partNotLoaded : failed.message || partWentWrong}
				onRetry={reset}
			/>
		);
		return this.props.fallback == null ? card : this.props.fallback(card);
	}
}
