// Sharing management of one access: a control of the recipient's own, limited
// to the powers picked here. The held control itself is never handed over,
// because it carries every power this reader has.
import { TextLine } from "../TextLine.tsx";
import { managedAccessText as text, narrowerPending } from "../../../lib/text/managed_access.ts";
import { type ReactNode, useState, useSyncExternalStore } from "react";
import { useManagedSession } from "../session/managed/context.tsx";
import type { ManagementPowers } from "../session/managed/access_powers.ts";
import { type DescribedControl, OWN_CONTROL } from "../session/managed/held_control.ts";
import { publishesHere } from "./control_facts.ts";
import { useAsyncAction } from "../async_action.ts";
import { useAccessPress } from "./access_press.ts";
import { useServerGate } from "../hooks.ts";
import { serverNeedLink } from "../../../lib/text/session.ts";
import { Button } from "../Button.tsx";
import { Checkbox } from "../Checkbox.tsx";
import { CopyField } from "../Copy.tsx";
import { Said } from "../Said.tsx";

const FLAGS = ["inspect", "pause", "resume", "revoke"] as const;
const NAMES = { inspect: text.inspect, pause: text.pausePower, resume: text.resumePower, revoke: text.revokePower };

/** The picks a narrower control's `powers` were chosen from. */
function picksOf(powers: ManagementPowers) {
	return {
		inspect: powers.inspect,
		pause: powers.pause,
		resume: powers.resume,
		revoke: powers.revoke,
		delegateControl: powers.delegateControl,
		edit: powers.editCeiling != null,
	};
}

export function ShareControl({ control }: { control: DescribedControl }) {
	const { management } = useManagedSession();
	useSyncExternalStore(management.subscribe, management.getVersion, management.getVersion);
	const serverGate = useServerGate();
	const own = control.state.powers;
	// Everything shared comes from the session's own access, so no link may
	// pause or revoke it.
	const flags = control.id === OWN_CONTROL ? FLAGS.filter((flag) => flag === "inspect") : FLAGS;
	const [chosen, setPicks] = useState({
		inspect: own.inspect === true,
		pause: false,
		resume: false,
		revoke: false,
		delegateControl: false,
		edit: false,
	});
	const [link, setLink] = useState("");
	const { said, press } = useAccessPress(control);
	// A narrower control whose answer was lost is asked for again with the
	// choices it was made with, until it is answered or given up.
	const pending = management.narrowerPending(control);
	const picks = pending == null ? chosen : picksOf(pending);
	// A fault the owner reported ends the run, which leaves the press usable.
	const share = useAsyncAction(async (signal) => {
		await press(async () => {
			const published = await management.share(
				control,
				pending ?? {
					inspect: picks.inspect,
					pause: picks.pause,
					resume: picks.resume,
					revoke: picks.revoke,
					delegateControl: picks.delegateControl,
					editCeiling: picks.edit ? own.editCeiling?.permissions ?? null : null,
					issueCeiling: null,
				},
			);
			if (!signal.aborted) setLink(published);
		});
	});
	const giveUp = useAsyncAction(async () => {
		await press(() => management.giveUpNarrower(control));
	});
	const locked = share.busy || giveUp.busy || link !== "" || pending != null;
	const check = (key: keyof typeof picks, allowed: boolean, children: ReactNode) => (
		<label className="check-row" key={key}>
			<Checkbox
				checked={picks[key]}
				disabled={locked || !allowed}
				onChange={() =>
					setPicks({ ...picks, [key]: !picks[key] })}
			/>
			{children}
		</label>
	);
	return (
		<>
			<TextLine guidance={pending == null}>{pending == null ? text.shareControlSaid : narrowerPending}</TextLine>
			<div className="question">
				<p className="group-label">{text.powersShare}</p>
				<div className="permission-picks">
					{flags.map((flag) => check(flag, own[flag] === true, <span>{NAMES[flag]}</span>))}
				</div>
			</div>
			{check(
				"edit",
				own.editCeiling != null,
				<span>
					<strong>{text.shareEdit}</strong>
					{text.shareEditSaid}
				</span>,
			)}
			{check(
				"delegateControl",
				true,
				<span>
					<strong>{text.delegateControl}</strong>
					{text.delegateControlSaid}
				</span>,
			)}
			{link ? <CopyField text={link} label={text.copyControl} /> : (
				<div className="actions">
					<Button
						variant="quiet"
						busy={share.busy}
						disabled={giveUp.busy}
						// A control link that leads here works through this browser's
						// Rooms server, so the server comes first.
						onClick={() => {
							if (!publishesHere(control) || serverGate(serverNeedLink) != null) void share.run();
						}}
					>
						{text.prepareControl}
					</Button>
					{pending != null && (
						<Button
							variant="quiet"
							busy={giveUp.busy}
							disabled={share.busy}
							onClick={() => void giveUp.run()}
						>
							{text.giveUpControl}
						</Button>
					)}
				</div>
			)}
			{said != null && <Said kind="failure">{said}</Said>}
		</>
	);
}
