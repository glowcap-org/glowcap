import {
	accessText as text,
	permissionDependency,
	permissionMatch,
	unavailablePermissions,
} from "../../../lib/text/access.ts";
// Preset mode is local editing state. Saved authority is explicit values.
import { type CSSProperties, useId, useState } from "react";
import {
	ROOMS_PERMISSIONS,
	type RoomsPermission,
	SESSION_CONTENT,
} from "../../../lib/generated/session_content_data.ts";
import { Checkbox } from "../controls/Checkbox.tsx";
import { Said } from "../controls/Said.tsx";
import { Choice, Choices } from "../controls/Choices.tsx";

type SessionPermission = typeof SESSION_CONTENT.declaration.permissions[number];
// Every permission a session declares has a reader name. The type says so.
const names: Record<SessionPermission, string> = {
	observeWorkspace: text.observeWorkspace,
	interactWorkspace: text.interactWorkspace,
	replaceWorkspace: text.replaceWorkspace,
	manageCustody: text.manageCustody,
	shareCustody: text.shareCustody,
	resolvePending: text.resolvePending,
	useOperations: text.useOperations,
	history: text.history,
	readArchive: text.readArchive,
	readFile: text.readFile,
};
const readerNames: Partial<Record<RoomsPermission, string>> = names;
const nameOf = (permission: RoomsPermission): string => readerNames[permission] ?? permission;
type Group = keyof typeof SESSION_CONTENT.groups;
const isGroup = (key: string): key is Group => Object.hasOwn(SESSION_CONTENT.groups, key);
const groups: readonly Group[] = Object.keys(SESSION_CONTENT.groups).filter(isGroup);
/** A group's permissions, widened so any permission can be looked up in it. */
const fieldsOf = (group: Group): readonly RoomsPermission[] => SESSION_CONTENT.groups[group];
interface PresetChoice {
	readonly name: string;
	readonly group: Group;
	readonly label: string;
	readonly description: string;
	readonly values: readonly RoomsPermission[];
}
const presets: readonly PresetChoice[] = Object.entries(SESSION_CONTENT.presets).map(([name, preset]) => ({
	name,
	group: preset.group,
	label: preset.label,
	description: preset.description,
	values: preset.values,
}));
/** The preset a group's permissions amount to, if they are exactly one. */
const presetOf = (group: Group, values: readonly RoomsPermission[]): PresetChoice | undefined =>
	presets.find((preset) =>
		preset.group === group &&
		fieldsOf(group).every((field) => values.includes(field) === preset.values.includes(field))
	);
/** The group's question lays out one row per answer, plus the custom one. */
type QuestionStyle = CSSProperties & Record<"--answers" | "--rows", number>;

/** A set of permissions in the words the picker uses: each group by the
 * preset it matches, or by its members when it matches none, then the reading
 * permissions one by one. A group holding nothing says nothing. */
export function permissionSummary(values: readonly RoomsPermission[]): string[] {
	const said: string[] = [];
	for (const group of groups) {
		const held = fieldsOf(group).filter((field) => values.includes(field));
		if (held.length === 0) continue;
		const preset = presetOf(group, values);
		if (preset != null) said.push(preset.label);
		else said.push(...held.map(nameOf));
	}
	const grouped = groups.flatMap(fieldsOf);
	for (const permission of SESSION_CONTENT.declaration.permissions) {
		if (!grouped.includes(permission) && values.includes(permission)) said.push(nameOf(permission));
	}
	return said;
}

export function permissionRefusal(values: readonly RoomsPermission[]): string {
	for (const value of values) {
		const prerequisite = ROOMS_PERMISSIONS[value].prerequisite;
		if (prerequisite != null && !values.includes(prerequisite)) {
			return permissionDependency(nameOf(value), nameOf(prerequisite));
		}
	}
	return "";
}

export function PermissionFields({ value, ceiling, busy = false, disabled = false, onChange }: {
	value: readonly RoomsPermission[];
	ceiling: readonly RoomsPermission[];
	/** The form these fields send is in flight (`Checkbox`'s `busy`). */
	busy?: boolean;
	disabled?: boolean;
	onChange(value: RoomsPermission[]): void;
}) {
	const id = useId();
	const [custom, setCustom] = useState<Partial<Record<Group, boolean>>>({});
	const toggle = (permission: RoomsPermission) =>
		onChange(value.includes(permission) ? value.filter((item) => item !== permission) : [...value, permission]);
	const independent = SESSION_CONTENT.declaration.permissions.filter((permission) =>
		!groups.some((group) => fieldsOf(group).includes(permission))
	);
	const refusal = permissionRefusal(value);
	const checkRow = (permission: RoomsPermission) => {
		const barred = !ceiling.includes(permission) && !value.includes(permission);
		return (
			<label className="check-row" key={permission}>
				<Checkbox
					checked={value.includes(permission)}
					busy={busy && !barred}
					disabled={disabled || barred}
					onChange={() => toggle(permission)}
				/>
				<span>{nameOf(permission)}</span>
			</label>
		);
	};
	return (
		<>
			<div className="permission-groups">
				{groups.map((group) => {
					const candidates = presets.filter((preset) => preset.group === group);
					const match = presetOf(group, value);
					const style: QuestionStyle = {
						"--answers": candidates.length + 1,
						"--rows": candidates.length + 2,
					};
					const customizing = custom[group] === true || match == null;
					const labelId = `${id}-${group}`;
					return (
						<div
							className="question permission-group"
							key={group}
							style={style}
						>
							<p className="group-label" id={labelId}>
								{SESSION_CONTENT.groupLabels[group]}
							</p>
							<Choices labelledBy={labelId}>
								{candidates.map((preset) => {
									const { name, values } = preset;
									const unavailable = values.filter((permission) => !ceiling.includes(permission));
									const barred = unavailable.length > 0;
									return (
										<div className="choice-row" key={name}>
											<Choice
												name={labelId}
												checked={!customizing && match?.name === name}
												busy={busy && !barred}
												disabled={disabled || barred}
												onChange={() => {
													setCustom((prior) => ({ ...prior, [group]: false }));
													onChange([
														...value.filter((permission) =>
															!fieldsOf(group).includes(permission)
														),
														...values,
													]);
												}}
											>
												<strong>{preset.label}</strong>
												{preset.description}
												{barred && (
													<span className="choice-aside" data-tone="warn">
														{unavailablePermissions(
															unavailable.map((permission) => nameOf(permission)),
														)}
													</span>
												)}
											</Choice>
										</div>
									);
								})}
								<div className="choice-row">
									<Choice
										name={labelId}
										checked={customizing}
										busy={busy}
										disabled={disabled}
										onChange={() => setCustom((prior) => ({ ...prior, [group]: true }))}
									>
										<strong>{text.custom}</strong>
										{text.customSaid}
										{custom[group] && match && (
											<span className="choice-aside">{permissionMatch(match.label)}</span>
										)}
									</Choice>
									{customizing && (
										<div className="permission-picks" data-arrival="rise">
											{fieldsOf(group).map(checkRow)}
										</div>
									)}
								</div>
							</Choices>
						</div>
					);
				})}
			</div>
			<div className="question">
				<p className="group-label">{text.reading}</p>
				<div className="permission-picks">{independent.map(checkRow)}</div>
			</div>
			{refusal && <Said kind="warning">{refusal}</Said>}
		</>
	);
}
