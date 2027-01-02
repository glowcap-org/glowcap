// Putting something on the clipboard, and saying so.
//
// A copy has no visible result, because the clipboard is somewhere the page
// cannot show, so a control that only depresses leaves a reader to find out by
// pasting. Everything that copies therefore answers in the same two ways at
// once. The mark becomes a tick, and a short "Copied" stands over the control
// for a moment. Then both go back to offering. That chip is also the accessible
// reply, because it is a live region rather than a swapped label, and an
// `aria-label` that changes under a pointer press is announced by some screen
// readers and not others.
//
// A write the browser refused has nothing on the control left to say, and that
// is a toast, above the page, including above a modal, which is where a
// locator is copied from.
//
// The write itself lives in `clipboard.ts`. `navigator.clipboard` is absent
// outside a secure context, and a page may be denied it outright. Both arrive
// here rather than at each caller, so no site can half-handle them and leave a
// press unanswered.

import { type MouseEvent, type ReactNode, useEffect, useMemo, useState } from "react";
import { useAsyncAction } from "../behavior/async_action.ts";
import { busyPress, useProgress } from "../behavior/presentation.ts";
import { Icon } from "./icons.tsx";
import { IconButton, type IconButtonProps } from "./IconButton.tsx";
import { writeClipboard } from "./clipboard.ts";
import { type AppActs, useAppActs } from "../state/app_acts.ts";
import { copyError, factPending } from "../../../lib/text/controls.ts";
import { refusalText } from "../../../lib/text/failure.ts";

/** How long the reply stands. Long enough to read after the eye comes back to
 * the control, short enough that the control is offering again by the time a
 * reader wants a second copy. */
const replyMs = 1600;

/** Menu items disappear on selection. They share the write and failure
 * handling with persistent controls without keeping a reply timer. */
export async function copyText(app: AppActs, text: string, from: Element | null): Promise<boolean> {
	try {
		await writeClipboard(text, from ?? document.body);
		return true;
	} catch (error) {
		app.toast("failure", refusalText(error));
		return false;
	}
}

/** The act itself: write, answer, and go back to offering.
 *
 * The timer can outlive the control that set it, because closing the settings
 * dialog or repainting the log unmounts one mid-reply. `from` is the control
 * that was pressed, so the write can take a selection inside a modal rather
 * than on the inert document underneath it. */
function useCopy(text: string | null) {
	const app = useAppActs();
	// A reply needs an identity, never a retained copy of a capability.
	// oxlint-disable-next-line react/exhaustive-deps -- a different text starts a new reply lifetime
	const subject = useMemo(() => Symbol(), [text]);
	const [reply, setReply] = useState<symbol | null>(null);
	const write = useAsyncAction(async (signal, from: Element) => {
		setReply(null);
		if (text != null && await copyText(app, text, from) && !signal.aborted) setReply(subject);
	});
	// The control can stay in place while its address or subject changes.
	useEffect(() => {
		if (reply == null) return;
		if (reply !== subject) {
			setReply(null);
			return;
		}
		const back = setTimeout(() => setReply(null), replyMs);
		return () => clearTimeout(back);
	}, [reply, subject]);
	const copy = ({ currentTarget }: MouseEvent<HTMLButtonElement>) => void write.run(currentTarget);
	return { copied: reply === subject, copy, writing: write.busy };
}

const SAID = "Copied";

/** The reply, rendered whether or not it says anything, so that saying it is a
 * change inside a region assistive software is already watching. */
function Said({ copied }: { copied: boolean }) {
	return <span className="copy-said" role="status" data-said={SAID}>{copied ? SAID : ""}</span>;
}

type CopyButtonProps =
	& Omit<IconButtonProps, "icon" | "label" | "onClick" | "disabled">
	& {
		/** What lands on the clipboard, or null while it is not known yet. */
		text: string | null;
		/** What this copies, named for a reader who cannot see the icon. */
		label: string;
	};

/** A control beside the thing it copies. */
export function CopyButton({ text, label, ...button }: CopyButtonProps) {
	const { copied, copy, writing } = useCopy(text);
	return (
		<span className="copy">
			<IconButton
				{...button}
				icon={copied ? "check" : "copy"}
				label={label}
				tone={copied ? "teal" : button.tone}
				disabled={text === null}
				busy={writing || button.busy}
				onClick={copy}
			/>
			<Said copied={copied} />
		</span>
	);
}

/** The control at the end of an error's words, which copies all of them. */
export function CopyError(
	{ text, tone, size = "small" }: { text: string } & Pick<IconButtonProps, "tone" | "size">,
) {
	return <CopyButton className="said-copy" text={text} label={copyError} size={size} variant="ghost" tone={tone} />;
}

type CopyFieldProps = {
	/** The value is being read. An unavailable value alone says nothing about progress. */
	reading?: boolean;
	/** What the field shows and what lands on the clipboard, or null while it is
	 * not known yet. A locator this window has not settled on has nothing to
	 * copy, and the field says so by being unpressable rather than by copying
	 * the placeholder. */
	text: string | null;
	/** What this copies, named for a reader who cannot see the mark. */
	label: string;
	/** The same text drawn another way, where it must break in its own places. */
	drawn?: ReactNode;
	/** Names the text itself, for anything that reads what the field shows. */
	id?: string;
	/** One line, cut with an ellipsis, while the whole value remains on the
	 * clipboard and in the title. This is the default because capability URIs
	 * are usually an action, not prose to dominate the surface. Pass false only
	 * where reading and comparing the complete value is the task. */
	compact?: boolean;
};

/** Text the page shows so a reader can take it away.
 *
 * The whole field is the control. It looks like a field because that is what
 * the text is, but nothing in it can be typed into, so the only thing a press
 * could mean is the one thing a reader wants. A small target in the corner
 * would be asking them to aim at it for no reason. The mark stays in that
 * corner anyway, because it is what says a press does anything at all.
 *
 * Being one button rather than a field with a button in it is also what lets
 * the text run to any length. The corner is held open by the field's own
 * padding, so a value that wraps to three lines stops short of the mark on
 * every one of them, and a value that fits on one sits beside it. */
export function CopyField({ text, drawn, label, id, compact = true, reading = false }: CopyFieldProps) {
	const { copied, copy, writing } = useCopy(text);
	const waiting = useProgress(writing);
	return (
		<button
			type="button"
			className="copy-field"
			aria-label={label}
			title={compact && text !== null ? `${label}: ${text}` : label}
			data-copied={copied ? "" : undefined}
			data-compact={compact || undefined}
			aria-busy={reading || undefined}
			{...busyPress(writing, text === null, copy)}
		>
			<span id={id} className="copy-field-text" translate="no">{drawn ?? text ?? factPending}</span>
			<span className="copy-field-mark" aria-hidden="true">
				{reading || waiting
					? <span className="progress-ring" />
					: <Icon name={copied ? "check" : "copy"} size={15} />}
			</span>
			<Said copied={copied} />
		</button>
	);
}
