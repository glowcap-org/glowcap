// Saying where you are, at whichever level you are saying it about.
//
// One word (here, or why you stepped out) and three places it can be said:
// everywhere, on one directory, or in one room. They fall through outward, so
// the ordinary reader touches only the first, and the other two are there for
// somebody who wants to be away in one place and not another. Which level
// answers for a room is `standingFor`. This is the control, and it is the
// same control at all three because it is the same question.
//
// A level with nothing of its own to say shows what it follows rather than an
// answer of its own, because "here" and "here because you are" are different
// facts and only one of them survives you stepping out.

import { useChangeGroup } from "../behavior/commitment.tsx";
import { useFormSave } from "../behavior/form_save.ts";
import { busyPress, ControlProgress, useProgress } from "../behavior/presentation.ts";
import { Said } from "../controls/Said.tsx";
import { useTextArrival } from "../behavior/text_arrival.ts";
import { type ReactNode, useLayoutEffect, useState } from "react";
import { MAX_AWAY } from "../../../lib/generated/application_data.ts";
import { PLAIN_AWAY } from "../../../lib/limits.ts";
import { MenuLayer, MenuList, MenuRow, useMenu } from "../controls/Menu.tsx";
import { standingRefused } from "../../../lib/text/controls.ts";
import { standingLabel, standingWhyLabel } from "../../../lib/text/conversation.ts";
import {
	standingAway,
	standingFollow,
	standingHere,
	standingReasonPlaceholder,
	standingSay,
} from "../../../lib/text/controls.ts";
import { unsavedAwayLead } from "../../../lib/text/page.ts";

/** What to call a standing on the control itself: the word somebody wrote, or a
 * plain name for each of the two ordinary answers. */
function standingSaid(standing: string): string {
	if (standing === "") return standingHere;
	return standing === PLAIN_AWAY ? standingAway : standing;
}

export function StandingMenu(
	{
		own,
		effective,
		follows,
		about,
		onSay,
		actions = [],
		disabled,
		undrawn = false,
		pending = false,
		up,
		id,
		card = null,
		face,
		faceClass,
		label,
	}: {
		/** This level's own word, or null while it follows the next one out. */
		own: string | null;
		/** What is in force here, once the levels have been read. */
		effective: string;
		/** What this level follows when it has nothing of its own, named for a
		 * reader ("you", "this directory"). Undefined at the outermost level,
		 * which follows nothing and so cannot be handed back. */
		follows?: string;
		/** Where this standing applies, for the label: "you", "this directory",
		 * "#lobby". */
		about: string;
		onSay: (own: string | null) => void | Promise<void>;
		/** Contextual acts that belong to the trigger rather than to standing. The
		 * rail footer uses these for its directory-scoped identity grants. */
		actions?: readonly { label: string; disabled?: boolean; onPick(): void }[];
		/** The card this stands on, whose closing asks about a typed reason. */
		card?: string | null;
		/** Draw the standing as a fact without offering mutation. */
		disabled: boolean;
		/** This has no place on the page now. What was typed in it is kept. */
		undrawn?: boolean;
		/** A change to this standing is still in flight where it is kept, so
		 * the trigger is busy as it is while its own press runs. */
		pending?: boolean;
		/** Whether the menu opens upward, for a control near the foot of the
		 * page. */
		up?: boolean;
		id?: string;
		/** The trigger's own face, in place of the word-chip the control draws by
		 * default. The rail's foot hands in the reader's whole identity lockup, so
		 * pressing who you are is how you change how you stand. */
		face?: ReactNode;
		/** The trigger's class while it wears a handed-in face. */
		faceClass?: string;
		/** What a listener hears the trigger called, when the handed-in face says
		 * more than the standing word alone. */
		label?: string;
	},
) {
	const { open, setOpen, holder, trigger, layer } = useMenu();
	const [reason, setReason] = useState("");
	// Nothing opens by itself when it has its place again.
	useLayoutEffect(() => {
		if (undrawn) setOpen(false);
	}, [undrawn, setOpen]);
	const { save: action, settling } = useFormSave(async (next: string | null) => {
		await onSay(next);
	}, (why) => standingRefused(about, why));
	// A closed menu keeps what was typed in it, and moving the page drops that.
	// Kept, the words are shown again, since the question did not say which.
	useChangeGroup(card, {
		dirty: reason.trim() !== "",
		lead: unsavedAwayLead,
		discard: () => {
			setOpen(false);
			setReason("");
			action.clear();
		},
		settling,
		reveal: () => {
			if (undrawn) return;
			// Under a card the menu would open over it, among things it is not about.
			const within = holder.current?.closest("dialog[open]") ?? null;
			if (within !== null || document.querySelector("dialog[open]") === null) setOpen(true);
		},
	});
	const busy = action.busy || pending;
	const progress = useProgress(busy);
	const away = effective !== "";
	const said = standingSaid(effective);
	const word = useTextArrival<HTMLSpanElement>(face === undefined ? said : undefined, true);
	const pick = (next: string | null) => {
		setOpen(false);
		// What was typed stays until a standing is taken, so a refused one is
		// still there to send again.
		void action.run(next).then(() => {
			if (action.owner.why === "") setReason("");
		});
	};
	if (undrawn) return null;
	return (
		<div className="standing" data-arrival={face === undefined ? "fade" : undefined} ref={holder}>
			<button
				type="button"
				id={id}
				ref={trigger}
				className={face !== undefined ? faceClass : away ? "standing-said away" : "standing-said"}
				aria-haspopup="menu"
				aria-expanded={open}
				{...busyPress(busy, disabled, () => setOpen((was) => !was))}
				data-busy={progress || undefined}
				aria-label={label ?? standingLabel(about, said.toLowerCase())}
			>
				{face ?? (
					<>
						<span className="standing-pip" aria-hidden="true" />
						<span className="standing-word" ref={word}>{said}</span>
					</>
				)}
			</button>
			<ControlProgress active={progress} label={label ?? standingLabel(about, said.toLowerCase())} />
			{action.why !== "" && <Said kind="failure">{action.why}</Said>}
			{open && !disabled && !busy && (
				<MenuLayer holder={holder} layer={layer} className={face !== undefined ? "at-foot" : undefined}>
					<MenuList className={up ? "line-menu standing-menu above" : "line-menu standing-menu"}>
						{follows !== undefined && (
							<MenuRow
								className="line-menu-row"
								marked={own === null}
								first
								onPick={() => pick(null)}
							>
								{standingFollow(follows)}
							</MenuRow>
						)}
						<MenuRow
							className="line-menu-row"
							marked={own !== null && effective === ""}
							first={follows === undefined}
							onPick={() =>
								pick("")}
						>
							{standingHere}
						</MenuRow>
						<MenuRow
							className="line-menu-row"
							marked={own !== null && away}
							onPick={() =>
								pick(PLAIN_AWAY)}
						>
							{standingAway}
						</MenuRow>
						{
							/* A reason is still away, so it is written where away is chosen
						    rather than behind a second step. Empty and submitted means
						    here, which is the same answer the row above gives. */
						}
						<form
							className="standing-why"
							onSubmit={(event) => {
								event.preventDefault();
								pick(reason);
							}}
						>
							<input
								type="text"
								value={reason}
								maxLength={MAX_AWAY}
								placeholder={standingReasonPlaceholder}
								enterKeyHint="done"
								autoCapitalize="sentences"
								aria-label={standingWhyLabel(about)}
								onChange={(event) => {
									action.clear();
									setReason(event.target.value);
								}}
							/>
							<button type="submit" className="standing-say">{standingSay}</button>
						</form>
						{actions.length > 0 && (
							<div className="standing-actions" role="none">
								{actions.map((action) => (
									<MenuRow
										key={action.label}
										className="line-menu-row"
										disabled={action.disabled}
										onPick={() => {
											setOpen(false);
											action.onPick();
										}}
									>
										{action.label}
									</MenuRow>
								))}
							</div>
						)}
					</MenuList>
				</MenuLayer>
			)}
		</div>
	);
}
