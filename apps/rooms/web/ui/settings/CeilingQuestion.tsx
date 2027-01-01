// How far a control's management may reach, asked as one question: not at
// all, within what this access itself is given, as far as the issuing control
// reaches, or a custom limit picked in the row that offers it.
import { useId } from "react";
import { accessText as text, allowedPermissions } from "../../../lib/text/access.ts";
import type { RoomsPermission } from "../../../lib/generated/session_content_data.ts";
import { PermissionFields, permissionSummary } from "./PermissionFields.tsx";
import { Question } from "../controls/Question.tsx";

type CeilingMode = "none" | "within" | "all" | "custom";
export interface CeilingAnswer {
	mode: CeilingMode;
	custom: RoomsPermission[];
}
export const NO_CEILING: CeilingAnswer = { mode: "none", custom: [] };

/** The limit an answer grants, or null when it grants none. `within` follows
 * the access's own permissions, bounded by what the issuing control allows. */
export function ceilingOf(
	answer: CeilingAnswer,
	permissions: readonly RoomsPermission[],
	available: readonly RoomsPermission[] | undefined,
): RoomsPermission[] | null {
	if (available == null || answer.mode === "none") return null;
	if (answer.mode === "all") return [...available];
	const chosen = answer.mode === "within" ? permissions : answer.custom;
	return chosen.filter((permission) => available.includes(permission));
}

export function CeilingQuestion({ label, words, answer, permissions, available, busy = false, disabled, onChange }: {
	label: string;
	/** What each answer allows, in this question's terms. */
	words: Readonly<Record<CeilingMode, string>>;
	answer: CeilingAnswer;
	/** The access's own permissions, which `within` follows. */
	permissions: readonly RoomsPermission[];
	/** The issuing control's limit for this power, or undefined when it has none to pass on. */
	available: readonly RoomsPermission[] | undefined;
	/** The form this question sends is in flight, as `PermissionFields` takes it. */
	busy?: boolean;
	disabled: boolean;
	onChange(answer: CeilingAnswer): void;
}) {
	const id = useId();
	// Only "not allowed" stands when no limit can be passed on.
	const barred = available == null;
	const allows = (mode: CeilingMode) => (
		<>
			{words[mode]}
			{!barred && (
				<span className="choice-aside">
					{allowedPermissions(
						permissionSummary(ceilingOf({ ...answer, mode }, permissions, available) ?? []),
					)}
				</span>
			)}
		</>
	);
	return (
		<Question
			id={`${id}-label`}
			label={label}
			answers={[
				{ key: "none", name: text.ceilingNone, said: words.none },
				{ key: "within", name: text.ceilingWithin, said: allows("within"), barred },
				{ key: "all", name: text.ceilingAll, said: allows("all"), barred },
				{
					key: "custom",
					name: text.custom,
					said: words.custom,
					barred,
					opens: (
						<div className="ceiling-picker">
							<PermissionFields
								value={answer.custom}
								ceiling={available ?? []}
								busy={busy && !barred}
								disabled={disabled || barred}
								onChange={(custom) => onChange({ ...answer, custom })}
							/>
						</div>
					),
				},
			]}
			chosen={answer.mode}
			busy={busy}
			disabled={disabled}
			onChoose={(mode) => onChange({ ...answer, mode })}
		/>
	);
}
