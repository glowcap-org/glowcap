// How the conversation card's body arrives. The body is its own chunk, and
// the card holds its load as state: not asked for, on its way, arrived, or
// failed. The helpers decide each step, the hook runs them, and `LoadedBody`
// draws each state. React's `lazy` keeps a rejected load for as long as the
// page lives, so a load the reader can ask for again is held here.
import { type ComponentProps, useCallback, useEffect, useRef, useState } from "react";
import { convBodyPart } from "../../../lib/text/conversation.ts";
import { LocalRefusal } from "../../../lib/text/failure.ts";
import { CrashCard } from "../controls/ErrorBoundary.tsx";
import { LoadingSurface } from "../controls/Loading.tsx";

/** The conversation card's body, which loads inside its open dialog. */
function loadConvBody(): Promise<typeof import("./ConvBody.tsx")> {
	return import("./ConvBody.tsx");
}

/** The card's body component, as its chunk exports it. */
type Body = Awaited<ReturnType<typeof loadConvBody>>["ConvBody"];

/** The card's body graph: not asked for, on its way, arrived, or failed with
 * the cause. Only an open card holds a failure: the reader who opens the
 * card later meets a fresh fetch, not an old refusal. */
export type BodyLoad =
	| { state: "unfetched" }
	| { state: "loading" }
	| { state: "ready"; Part: Body }
	| { state: "failed"; cause: Error };

/** A load that did not arrive: the card's refusal with the cause attached
 * while the card is open, and nothing fetched while it is closed. */
export function bodyFailed(cause: unknown, open: boolean): BodyLoad {
	if (!open) return { state: "unfetched" };
	return { state: "failed", cause: new LocalRefusal("conversation-details-unavailable", { cause }) };
}

/** What an attempt's outcome makes of the state: an attempt that is no longer
 * the latest leaves the state as it is. */
export function settleBody(current: BodyLoad, attempt: number, latest: number, outcome: BodyLoad): BodyLoad {
	return attempt === latest ? outcome : current;
}

/** What the card opening or closing asks of the load: a fetch when nothing
 * is fetched or on its way, and a failure forgotten once the card closes. */
export function bodyStep(load: BodyLoad, open: boolean): "fetch" | "forget" | null {
	if (load.state === "unfetched") return "fetch";
	return !open && load.state === "failed" ? "forget" : null;
}

// The body is held state and not `lazy()`: a module that has arrived draws in
// the dialog's own first frame, and a failed fetch can be tried again. The
// fetch starts with the card so a first open finds the body.
export function useConvBody(open: boolean): { load: BodyLoad; again: () => void } {
	const [load, setLoad] = useState<BodyLoad>({ state: "unfetched" });
	const latest = useRef(0);
	const now = useRef({ load, open });
	now.current = { load, open };
	const again = useCallback(() => {
		const attempt = ++latest.current;
		const settle = (outcome: BodyLoad) =>
			setLoad((current) => settleBody(current, attempt, latest.current, outcome));
		setLoad({ state: "loading" });
		loadConvBody().then(
			(module) => settle({ state: "ready", Part: module.ConvBody }),
			(cause) => settle(bodyFailed(cause, now.current.open)),
		);
	}, []);
	useEffect(() => {
		const step = bodyStep(now.current.load, open);
		if (step === "fetch") again();
		if (step === "forget") setLoad({ state: "unfetched" });
	}, [open, again]);
	return { load, again };
}

/** What stands in the body's place until it arrives: the loading surface, or
 * the card that says a load failed and asks for it again. */
export function BodyPending({ load, again }: { load: Exclude<BodyLoad, { state: "ready" }>; again: () => void }) {
	// `again` belongs to the card that owns this load and lasts as long as it does.
	if (load.state === "failed") {
		return <CrashCard part={convBodyPart} place={again} message={load.cause.message} onRetry={again} />;
	}
	return <LoadingSurface what={convBodyPart} layout="pane" />;
}

/** The body once it has arrived, and what stands in its place until then. */
export function LoadedBody({ load, again, ...props }: { load: BodyLoad; again: () => void } & ComponentProps<Body>) {
	if (load.state === "ready") return <load.Part {...props} />;
	return <BodyPending load={load} again={again} />;
}
