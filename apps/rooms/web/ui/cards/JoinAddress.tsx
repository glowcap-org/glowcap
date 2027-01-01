// The address field of the join card: the directory a room lands in, typed
// or picked from the ones this tab already holds.

import { directoryName } from "../state/rooms/directory_name.ts";
import type { DirId } from "../rust/directory_id.ts";
import { addressField } from "../behavior/field.ts";
import { Icon } from "../controls/icons.tsx";
import { type DirectoryDestinationContext, joinAddressPlaceholder } from "../state/joining/joining.ts";
import {
	joinAddressHintFor,
	joinChangeHome,
	joinCheckServer,
	joinChooseDirectory,
	joinHideDirectories,
	joinHomeAway,
	joinUseServer,
} from "../../../lib/text/join.ts";
import { Button } from "../controls/Button.tsx";
import { useOpenModal } from "../behavior/modal.ts";
import { useRoomsState } from "../state/use_state.ts";
import { useAppActs } from "../state/app_acts.ts";
import { DirectoryPicks, typeAnotherAddress } from "../rooms/DirectoryPicks.tsx";
import { JoinField, JoinPrefix } from "./JoinField.tsx";
import { MenuLayer, useMenu } from "../controls/Menu.tsx";
import type { DirView } from "../state/rooms/directory.ts";

export function JoinAddress(
	{ address, dirs, defaultAddress, directoryContext, invalid, describedBy, onAddress }: {
		address: string;
		dirs: ReadonlyMap<DirId, DirView>;
		defaultAddress: string | null;
		directoryContext: DirectoryDestinationContext;
		invalid?: boolean;
		describedBy?: string;
		onAddress: (address: string) => void;
	},
) {
	const { open, setOpen, holder, trigger, layer } = useMenu();
	return (
		<div className="join-field-wrap" ref={holder}>
			<JoinField invalid={invalid}>
				<JoinPrefix
					id="joinAddress"
					ref={trigger}
					className="join-prefix-dir"
					label={open ? joinHideDirectories : joinChooseDirectory}
					aria-haspopup="menu"
					aria-expanded={open}
					onClick={() => setOpen((was) => !was)}
				>
					<Icon name="directory" size={18} />
				</JoinPrefix>
				<input
					id="joinAddressField"
					name="joinAddressField"
					enterKeyHint="next"
					placeholder={joinAddressPlaceholder(defaultAddress)}
					value={address}
					aria-describedby={describedBy}
					aria-invalid={invalid === true}
					onChange={(e) => onAddress(e.target.value)}
					{...addressField}
				/>
			</JoinField>
			{
				/* The addresses already in hand, from the mark that stands for this
				    field. An address is forty characters nobody can retype, and every one
				    of these was typed or pasted once already. The only reason the field
				    is empty on the way back to it is that the field is where a *new* one
				    goes. Leaving it empty means this page's own directory, so that one
				    clears rather than fills. The last row is the way to an address that
				    is in none of them, and here it is the short way: the field it hands
				    over is the one this menu hangs from. */
			}
			{open && (
				<MenuLayer holder={holder} layer={layer} owner="joinForm">
					<DirectoryPicks
						className="address-picks"
						address={address}
						dirs={dirs}
						context={directoryContext}
						onPick={(picked) => {
							setOpen(false);
							onAddress(picked);
						}}
						onElsewhere={() => typeAnotherAddress(() => setOpen(false))}
					/>
				</MenuLayer>
			)}
		</div>
	);
}

/** What a blank address means, with the link that changes it. While home is
 * disconnected the link offers the directory this server hosts instead, unless
 * the server is away too. */
export function JoinAddressHint(
	{ context, homeAway, onServed }: {
		context: DirectoryDestinationContext;
		homeAway: boolean;
		onServed: (address: string) => void;
	},
) {
	const app = useAppActs();
	const openModalFrom = useOpenModal();
	const { home, served, serverAway } = context;
	const hasServer = useRoomsState((state) => state.server != null);
	const settings = (label: string) => (
		<Button
			variant="link"
			className="inline-link"
			aria-haspopup="dialog"
			onClick={(event) =>
				openModalFrom(event.currentTarget, () => {
					app.setSettingsTab("connection");
					app.openSettings();
				})}
		>
			{label}
		</Button>
	);
	if (homeAway) {
		return (
			<>
				{joinHomeAway} {served == null || served.id === home || serverAway ? settings(joinChangeHome) : (
					<Button
						id="joinUseServer"
						variant="link"
						className="inline-link"
						onClick={() => onServed(served.address)}
					>
						{joinUseServer}
					</Button>
				)}
			</>
		);
	}
	const hint = joinAddressHintFor(home == null ? null : directoryName(home, null), context.defaultDirectory != null);
	if (typeof hint === "string") return hasServer ? <>{hint} {settings(joinCheckServer)}</> : hint;
	return <>{hint.start}{settings(hint.setting)}{hint.end}</>;
}
