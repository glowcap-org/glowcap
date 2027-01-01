// An agent's harness and settings in its session's head, beside the title,
// where a conversation's header holds its own. A member of the conversation
// changes a setting there, where each one is drawn as a control: one that
// offers values opens a menu of them, and a toggle is a switch that turns
// over when pressed. A switch is named by its setting alone and says on or
// off as its state, so a screen reader hears the state once. The change
// settles once the agent answers it, and a refused one says why beside them.
// While a change is pending each control refuses a press but stays where the
// keyboard can reach it, so the control a reader chose with keys keeps focus.
// A copy outside the conversation, or of an ended session, shows the same
// words as plain text. The session's view is the one place a setting changes.
import { liveSettingRefused } from "../../../../lib/text/live.ts";
import { useCallback, useId, useLayoutEffect, useRef, useState } from "react";
import { THREAD_SET_VERB } from "../../../../lib/generated/application_data.ts";
import type { Thread, ThreadSetting } from "../../../../lib/live/thread.ts";
import {
	liveSessionPrepare,
	liveSessionPrepareNotice,
	liveSessionPreparing,
	liveSessionSettingsUnavailable,
	liveSessionUnconfirmed,
	liveSettingChange,
	liveSettingNamed,
	liveSettingOff,
	liveSettingOn,
	liveSharedSettings,
} from "../../../../lib/text/live_opened.ts";
import { MenuLayer, MenuList, MenuRow, useMenu } from "../../controls/Menu.tsx";
import { ControlProgress, useProgress } from "../../behavior/presentation.ts";
import { type ControlPress, ControlRefused, useControl } from "../control.tsx";
import { useAct } from "../act.ts";
import type { LiveDrawn } from "../kind.ts";
import { useLivePlace } from "../place.ts";

/** A setting as a person reads it: the name of the value it holds, or its
 * own name with on or off. */
function settingText(setting: ThreadSetting): string {
	const { value } = setting;
	if ("toggle" in value) return value.toggle ? liveSettingOn(setting.name) : liveSettingOff(setting.name);
	const { current, choices } = value.choice;
	return choices.find((choice) => choice.value === current)?.name ?? current;
}

/** The body of the thread's `set` verb that gives setting `id` `value`. */
export function setBody(id: string, value: string | boolean): string {
	return JSON.stringify({ id, value });
}

export function holdsSetting(settings: readonly ThreadSetting[], body: string): boolean {
	const { id, value } = JSON.parse(body) as { id: string; value: string | boolean };
	const held = settings.find((setting) => setting.id === id)?.value;
	return held != null && ("toggle" in held ? held.toggle : held.choice.current) === value;
}

/** The explicit setup act carries no prompt and cannot start an agent turn. */
export const PREPARE = JSON.stringify({ prepare: true });

/** The harness, then the session's settings, in one row. A chosen value
 * is named by its setting for a screen reader and for a pointer over it, and
 * a toggle's words already hold its name. */
export function ThreadSettings({ value, call, readOnly }: LiveDrawn<Thread>) {
	const place = useLivePlace();
	// The operator's copy holds the session's own control. Every other member
	// in the conversation changes a setting by a set act the thread reads.
	const control = useControl(readOnly ? null : call, value.control, THREAD_SET_VERB, liveSettingRefused);
	const act = useAct(
		"set",
		!readOnly && value.status === "open" && control == null,
		undefined,
		{ confirms: (body) => holdsSetting(value.settings, body) },
	);
	const prepare = useAct(
		"set",
		!readOnly && value.setup === true && place?.room === null,
		undefined,
		{
			confirms: () => value.setup !== true,
			confirmation: { ms: 22_000, message: liveSessionUnconfirmed },
		},
	);
	const setup = value.setup === true && !readOnly;
	const press = setup ? prepare : control ?? act;
	const hasControl = press != null;
	const [held, setHeld] = useState(hasControl);
	const open = value.status === "open";
	useLayoutEffect(() => {
		if (hasControl) setHeld(true);
		else if (!open) setHeld(false);
	}, [open, hasControl]);
	const controls = hasControl || (open && held);
	const pending = useProgress(press?.busy === true);
	// The worker can report readiness before its settings. Follow focus through
	// the interim message only while the reader stays on the replaced element.
	const focusedRow = useRef<HTMLElement | null>(null);
	const handoffRef = useCallback((element: HTMLElement | null) => {
		if (element == null) return;
		return () => {
			focusedRow.current = document.activeElement === element ? element.closest(".live-thread-settings") : null;
		};
	}, []);
	useLayoutEffect(() => {
		if (setup) return;
		const row = focusedRow.current;
		focusedRow.current = null;
		if (row?.isConnected && document.activeElement === document.body) {
			row.querySelector<HTMLElement>("button, .guidance")?.focus({ preventScroll: true });
		}
	});
	const guidanceId = useId();
	const shared = value.shared_settings === true;
	const guidance = [setup && liveSessionPrepareNotice, shared && liveSharedSettings].filter(Boolean).join(" ");
	return (
		<>
			<div className="live-meta live-thread-settings">
				<span>{value.harness}</span>
				{setup && (
					<span className="live-setting-holder">
						<button
							type="button"
							className="live-setting"
							ref={handoffRef}
							aria-describedby={guidanceId}
							aria-disabled={prepare == null || prepare.busy || undefined}
							data-setting-pending={prepare?.busy || undefined}
							onClick={() => {
								if (prepare != null && !prepare.busy) void prepare.run(PREPARE);
							}}
						>
							{pending ? liveSessionPreparing : liveSessionPrepare}
						</button>
					</span>
				)}
				{!value.setup && open && value.settings.length === 0 && (
					<span className="guidance" ref={handoffRef} tabIndex={-1}>{liveSessionSettingsUnavailable}</span>
				)}
				{value.settings.map((setting) => (
					<Setting
						key={setting.id}
						setting={setting}
						press={press}
						keepControl={controls}
						description={shared ? guidanceId : undefined}
					/>
				))}
				<ControlProgress active={pending} label={setup ? liveSessionPreparing : liveSettingChange} />
			</div>
			{guidance && <p className="live-meta guidance" id={guidanceId} data-arrival="rise">{guidance}</p>}
			<ControlRefused press={press} />
		</>
	);
}

export function Setting({ setting, press, keepControl = false, description }: {
	setting: ThreadSetting;
	press: ControlPress | null;
	keepControl?: boolean;
	description?: string;
}) {
	const { value } = setting;
	// A retained copy can lose its live control while the follow opens
	// again. Keep the trigger and its menu in place until it answers.
	if (press == null && !keepControl) {
		return (
			<span title={setting.name}>
				{"choice" in value && <span className="unseen">{liveSettingNamed(setting.name)}</span>}
				{settingText(setting)}
			</span>
		);
	}
	const unavailable = press == null || press.busy;
	if ("toggle" in value) {
		return (
			<span className="live-setting-holder">
				<button
					type="button"
					role="switch"
					className="live-setting"
					aria-checked={value.toggle}
					aria-label={setting.name}
					aria-describedby={description}
					aria-disabled={unavailable || undefined}
					data-setting-pending={press?.busy || undefined}
					onClick={() => {
						if (press != null && !press.busy) void press.run(setBody(setting.id, !value.toggle));
					}}
				>
					{settingText(setting)}
				</button>
			</span>
		);
	}
	return <ChoiceMenu setting={setting} choice={value.choice} press={press} description={description} />;
}

/** A setting that offers values, as a menu of them with the one it holds
 * marked. Choices the agent groups are listed under their group's name. */
function ChoiceMenu(
	{ setting, choice, press, description }: {
		setting: ThreadSetting;
		choice: Extract<ThreadSetting["value"], { choice: unknown }>["choice"];
		press: ControlPress | null;
		description?: string;
	},
) {
	const { open, setOpen, holder, trigger, layer } = useMenu({ tabFromTrigger: true });
	const selected = choice.choices.find((offered) => offered.value === choice.current);
	const label = selected?.name ?? choice.current;
	const unavailable = press == null || press.busy;
	const pick = (value: string) => {
		if (press == null || press.busy) return;
		setOpen(false);
		// The row goes with the menu, so the keyboard stays on the setting.
		trigger.current?.focus();
		if (value !== choice.current) void press.run(setBody(setting.id, value));
	};
	return (
		<div className="live-setting-holder" ref={holder}>
			<button
				type="button"
				ref={trigger}
				className="live-setting"
				title={liveSettingNamed(setting.name) + label}
				aria-haspopup="menu"
				aria-expanded={open}
				aria-describedby={description}
				aria-disabled={unavailable || undefined}
				data-setting-pending={press?.busy || undefined}
				onClick={() => {
					if (!unavailable) setOpen((was) => !was);
				}}
			>
				<span className="unseen">{liveSettingNamed(setting.name)}</span>
				<span className="live-setting-value">{label}</span>
				<span className="clamp-chevron" aria-hidden="true" />
			</button>
			{open && (
				<MenuLayer holder={holder} layer={layer} watchRow>
					<MenuList className="line-menu live-setting-menu" label={setting.name}>
						{choice.choices.map((offered, at) => (
							<div key={offered.value} role="none" className="live-setting-choice">
								{offered.group != null && offered.group !== choice.choices[at - 1]?.group && (
									<span className="live-setting-group" role="presentation">{offered.group}</span>
								)}
								<MenuRow
									className="line-menu-row"
									marked={offered.value === choice.current}
									first={offered.value === choice.current || (selected == null && at === 0)}
									ariaDisabled={unavailable}
									onPick={() =>
										pick(offered.value)}
								>
									{offered.name}
								</MenuRow>
							</div>
						))}
					</MenuList>
				</MenuLayer>
			)}
		</div>
	);
}
