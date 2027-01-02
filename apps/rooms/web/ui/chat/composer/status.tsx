// The line under the field: what the field has to say about itself.
//
// One row for three things: what the draft is doing to the room's cap, what the
// keys do, and who else is typing. One row rather than a row each, because the
// composer reserves this height once and never moves when a line comes or goes.
// Why the field refuses is said inside the box, where its tools stood
// (`chat/composer/Composer.tsx`).
//
// The row reads left to right, what is standing then what is passing. A
// standing line is true until something changes it, such as a draft past the
// cap. A passing line is true only now: somebody is at their keyboard, and in a
// moment they are not.
// They sit beside each other rather than taking turns, so neither has to lose
// for the other to be read.
//
// Its own component, and its own subscription to who is typing, so a peer's
// keystroke repaints this row and not the whole composer around it.

import { Fragment, memo, useContext } from "react";
import { useTypingSaid } from "./bits.tsx";
import { ComposerScope } from "./pops.tsx";
import { keyLabel } from "./keys.ts";
import { useTextArrival } from "../../behavior/text_arrival.ts";
import { useAppActs } from "../../state/app_acts.ts";
import { useOpenModal } from "../../behavior/modal.ts";
import { composerHint, composerHintFormatting } from "../../../../lib/text/writing.ts";

export const ComposerStatus = memo(function ComposerStatus(
	{ enabled, capSaid, convKey, nick, mobile, directory, commands }: {
		/** Whether the field takes words, which is when a reminder of its keys helps. */
		enabled: boolean;
		/** What the draft is doing to the room's cap, or null while nothing. */
		capSaid: { over: boolean; said: string } | null;
		/** The conversation whose typers to name, or null with none open or
		 * when the field posts into a room thread, which carries no typing. */
		convKey: string | null;
		/** This reader's own name, which is never announced as typing. */
		nick: string;
		mobile: boolean;
		/** A directory conversation takes commands, so its reminder names those. */
		directory: boolean;
		/** Whether a slash in the field lists commands, which is when the
		 * reminder names the slash. */
		commands: boolean;
	},
) {
	const said = useTypingSaid(convKey, nick);
	const typing = useTextArrival<HTMLDivElement>(said, true);
	const scope = useContext(ComposerScope);
	const app = useAppActs();
	const openModalFrom = useOpenModal();
	// Which standing line holds its end of the row. Whether the two furniture
	// lines have earned it is still the stylesheet's call, because that is a
	// question about the caret.
	//
	// The shortcut reminder is desktop furniture and stays off a phone. The
	// room's cap does not: it is the only warning that a draft will not go, it
	// carries the alert a reader is told about, and hiding it on a phone once
	// left a Send button that silently did nothing. Decided here rather than by
	// a stylesheet rule, because the caret rule that shows the hint sets
	// `display` and outranks a plain `display: none` by specificity, which is
	// how the reminder came back on phones for one commit.
	const standing = capSaid !== null ? "cap" : enabled && !mobile ? "hint" : null;
	const hint = composerHint(directory, commands);
	return (
		<div className="composer-status">
			{standing === "cap" && capSaid !== null
				? (
					<div
						id={"lineRoom" + scope}
						className={capSaid.over ? "hint room-cap over" : "hint room-cap"}
						key={capSaid.over ? "over" : "near"}
						role={capSaid.over ? "alert" : undefined}
					>
						{capSaid.said}
					</div>
				)
				: standing === "hint"
				? (
					<div id={"hint" + scope} className="hint guidance" key={directory ? "directory" : "chat"}>
						{hint.map((item, at) => (
							<Fragment key={item.key}>
								{at > 0 && " · "}
								<b>{keyLabel(item.key)}</b> {item.does}
							</Fragment>
						))}
						{!directory && (
							<>
								{" · "}
								{
									/* The hint is up only while the field has the caret, and a
								    press would take the caret and the hint with it before the
								    press landed. Keeping the caret where it is on mousedown is
								    what lets the click arrive. The stylesheet keeps the hint up
								    while this control has focus for the keyboard's sake. */
								}
								<button
									type="button"
									id={"composerFormatting" + scope}
									className="hint-link"
									onMouseDown={(event) => event.preventDefault()}
									onClick={(event) =>
										openModalFrom(event.currentTarget, () => app.openHelp("writing"))}
								>
									{composerHintFormatting}
								</button>
							</>
						)}
					</div>
				)
				: null}
			{
				/* Last, because what is passing follows what is standing: the reader
			    keeps the cap's warning and still learns that somebody is
			    answering. Mounted while empty, so it can fade as it comes. */
			}
			<div ref={typing} id={"typing" + scope} className={said ? "typing show" : "typing"} aria-hidden="true">
				{said}
			</div>
		</div>
	);
});
