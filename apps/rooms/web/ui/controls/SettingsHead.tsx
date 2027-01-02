// The shared title row of Settings and Help: appearance, notifications, and
// the glossary. Help is an icon here rather than a tab, so it can sit pressed
// the same way the Settings control sits pressed while its layer is up.

import { createContext, type ReactNode, type Ref, useContext, useEffect, useMemo } from "react";
import { themeToggle } from "../../../lib/text/controls.ts";
import { IconButton } from "./IconButton.tsx";
import { ModalHead } from "./ModalHead.tsx";
import { useOpenModal } from "../behavior/modal.ts";
import { useAppActs } from "../state/app_acts.ts";
import { useRoomsState } from "../state/use_state.ts";
import { Said } from "./Said.tsx";
import { invariant } from "../../../lib/invariant.ts";
import { useAsyncAction } from "../behavior/async_action.ts";
import { useLateRefusal } from "../behavior/late_refusal.ts";
import { layerOf } from "../state/view/layers.ts";
import { helpTitle } from "../../../lib/text/help.ts";
import {
	notifyBlocked,
	notifyChanging,
	notifyOnMention,
	notifyToggle,
	operationsTitle,
	themeToDark,
	themeToLight,
} from "../../../lib/text/settings.ts";

const Notifications = createContext<{ busy: boolean; why: string; run: () => Promise<void> } | null>(null);

// Settings and Help can trade places while the browser still has one
// permission prompt open. Keep its lifetime independent of either header.
export function NotificationProvider({ children }: { children: ReactNode }) {
	const app = useAppActs();
	const shown = useRoomsState(({ layers }) => layerOf(layers, "settings") != null || layerOf(layers, "help") != null);
	const { busy, why, run, clear } = useAsyncAction(
		async () => (await app.toggleNotify()) ?? "",
		useLateRefusal((why) => why),
		shown,
	);
	useEffect(() => {
		if (!shown && why) clear();
	}, [shown, why, clear]);
	const value = useMemo(() => ({ busy, why, run }), [busy, why, run]);
	return <Notifications.Provider value={value}>{children}</Notifications.Provider>;
}

export function SettingsHead(
	{
		titleId,
		title,
		helpOpen,
		onOpenOps,
		named,
		closeId,
		closeRef,
		onClose,
		children,
	}: {
		titleId: string;
		title: string;
		helpOpen: boolean;
		/** The Operations control, present while any operations pane is
		 * enabled. It leads the toggle row from the left, apart from the
		 * window toggles, because it opens a layer about the server rather
		 * than changing something about this window. */
		onOpenOps?: () => void;
		/** The layer's one dismiss, an X at the row's end like the directory
		 * card's, so every modal is left the same way. A form's own Cancel
		 * beside its submit is an action and stays in the form. */
		closeId?: string;
		closeRef?: Ref<HTMLButtonElement>;
		onClose: () => void;
		/** Stable ids belong to the dialog that is the top layer. */
		named: boolean;
		children?: ReactNode;
	},
) {
	const openModalFrom = useOpenModal();
	const app = useAppActs();
	const theme = useRoomsState((state) => state.theme);
	const notifyOn = useRoomsState((state) => state.notifyOn);
	const notifications = useContext(Notifications);
	if (notifications == null) invariant(false, "rooms: the notification toggle needs its provider");
	const { busy: notifyBusy, why: notifyErr, run } = notifications;
	const id = (value: string) => named ? value : undefined;
	return (
		<div className="settings-head">
			<ModalHead
				titleId={id(titleId)}
				title={title}
				closeId={closeId}
				closeRef={closeRef}
				onClose={onClose}
			/>
			<div className="settings-toggles">
				{onOpenOps != null && (
					<IconButton
						id={id("opsBtn")}
						className="ops-lead"
						icon="wrench"
						label={operationsTitle}
						aria-pressed={false}
						onClick={onOpenOps}
					/>
				)}
				<IconButton
					id={id("themeToggle")}
					icon={theme === "dark" ? "sun" : "moon"}
					label={themeToggle}
					title={theme === "dark" ? themeToLight : themeToDark}
					onClick={() => app.setTheme(theme === "dark" ? "light" : "dark")}
				/>
				<IconButton
					id={id("notifyToggle")}
					icon={notifyOn ? "bell" : "bellOff"}
					label={notifyBusy ? notifyChanging : notifyToggle}
					title={notifyBusy ? notifyChanging : notifyOnMention}
					aria-pressed={notifyOn}
					aria-describedby={named && notifyErr ? "notifyHint" : undefined}
					busy={notifyBusy}
					onClick={() => void run()}
				/>
				<IconButton
					id={id("helpBtn")}
					icon="help"
					label={helpTitle}
					aria-pressed={helpOpen}
					onClick={(event) =>
						helpOpen ? app.closeLayer("help") : openModalFrom(event.currentTarget, () => app.openHelp())}
				/>
			</div>
			{
				/* Asked on open as well as on press: the pressed-on bell persists
			    across visits while the browser's permission does not, and a bell
			    drawn on over a permission revoked weeks ago notified nobody and
			    said nothing. */
			}
			{notifyErr
				? <Said id={id("notifyHint")} kind="warning" copies>{notifyErr}</Said>
				: notifyOn && typeof Notification !== "undefined" && Notification.permission !== "granted"
				? <Said id={id("notifyHint")} kind="warning">{notifyBlocked}</Said>
				: null}
			{children}
		</div>
	);
}
