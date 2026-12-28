// The page's settings dialog: session custody, capability holdings, and
// connection. Holdings separates live session possession
// from explicitly saved bearer authority. While any operations capability is
// live, the head also offers the Operations page that can use it.

import { memo, Suspense, useRef, useState } from "react";
import { settingsHoldingsTab, settingsSessionTab } from "../../../lib/text/session_places.ts";
import { connectionChoiceRefused, homeDirectoryRefused } from "../../../lib/text/controls.ts";
import { useFormSave } from "../form_save.ts";
import { serverNeedDm } from "../../../lib/text/session.ts";
import { useRoomsBrowser } from "../controller/browser.ts";
import { useRoomsSession } from "../controller/session.ts";
import { type DmMode, dmMode } from "../dm_transport.ts";
import { useManagedSession } from "../session/managed/context.tsx";
import { useServerGate, useSessionPermission } from "../hooks.ts";
import { SettingsHead } from "./SettingsHead.tsx";
import { useHeldModal, useModalDialog } from "../modal.ts";
import { type TabFace, Tabs } from "../Tabs.tsx";
import { anyOpsHeld, type OpsHeld } from "../ops/capabilities.ts";
import type { DirView } from "../directory.ts";
import type { RoomsSettingsTab, Theme } from "../../../lib/view_state.ts";
import type { ArchiveTargetView } from "../archive_model.ts";
import { arriving, loadSettingsConnection, loadSettingsHoldings, loadSettingsSession } from "../chunks.ts";
import type { HomeChoosing } from "./Connection.tsx";
import { ErrorBoundary } from "../ErrorBoundary.tsx";
import { LoadingSurface } from "../Loading.tsx";
import { useRequestReload } from "./request_reload.ts";
import { useChangeGroup, useCommitments } from "../commitment.tsx";
import { settingsConnectionTab, settingsTitle } from "../../../lib/text/settings.ts";
import { ModalCard } from "../ModalCard.tsx";
import { Surface, useAsyncAction } from "../async_action.ts";
import { useLateRefusal } from "../late_refusal.ts";
import { BOT_LINK_GROUP, SERVER_ADDRESS_GROUP } from "./change_groups.ts";

const Holdings = arriving(loadSettingsHoldings, (module) => module.Holdings);
const ConnectionSettings = arriving(loadSettingsConnection, (module) => module.ConnectionSettings);
const SessionSettings = arriving(loadSettingsSession, (module) => module.SessionSettings);

interface SettingsProps {
	open: boolean;
	theme: Theme;
	notifyOn: boolean;
	/** The directory this page came from, while this tab still holds it. Null
	 * before it has answered and after it has been given back, when Settings
	 * still knows the locator and has no session to open a card about. */
	dir: DirView | null;
	/** Which operations capabilities this tab holds, which draws the Operations control in the head. */
	opsHeld: OpsHeld;
	/** Whether the selected archive keeps message history. The Capabilities switch
	 * draws it and `session.setKeepHistory` flips it. */
	keepHistory: boolean;
	/** Where member-owned history is written. */
	archiveTarget: ArchiveTargetView;
	/** Which panel to show when this dialog mounts. */
	tab: RoomsSettingsTab;
	/** Keep the tree while another native dialog has the top layer. */
	retain?: boolean;
}

export const Settings = memo(function Settings(
	{ open, retain = false, theme, notifyOn, dir, opsHeld, keepHistory, archiveTarget, tab }: SettingsProps,
) {
	const { held, onExited } = useHeldModal(open, retain);
	if (!held) return null;
	return (
		<Surface shown={open}>
			<SettingsDialog
				open={open}
				retain={retain}
				onExited={onExited}
				theme={theme}
				notifyOn={notifyOn}
				dir={dir}
				opsHeld={opsHeld}
				keepHistory={keepHistory}
				archiveTarget={archiveTarget}
				tab={tab}
			/>
		</Surface>
	);
});

function SettingsDialog(
	{ open, retain, onExited, theme, notifyOn, dir, opsHeld, keepHistory, archiveTarget, tab }:
		& Omit<
			SettingsProps,
			"retain"
		>
		& {
			retain?: boolean;
			onExited: () => void;
		},
) {
	const browser = useRoomsBrowser();
	const commitments = useCommitments();
	const requestReload = useRequestReload();
	const session = useRoomsSession();
	const canAdminister = useSessionPermission("manageCustody");
	const titleId = "settingsTitle";
	const dialog = useRef<HTMLDialogElement>(null);
	// The chosen tab receives focus when the dialog opens.
	const chosenTab = useRef<HTMLButtonElement>(null);
	const managed = useManagedSession();
	const [savedDm] = useState(() => dmMode(managed.current?.intent.connection));
	const tabs: readonly TabFace<RoomsSettingsTab>[] = [
		{ id: "session", domId: "sessionTab", label: settingsSessionTab, panelId: "sessionPanel" },
		...(canAdminister
			? [
				{ id: "holdings", domId: "holdingsTab", label: settingsHoldingsTab, panelId: "holdingsPanel" },
			] as const
			: []),
		{
			id: "connection",
			domId: "connectionTab",
			label: settingsConnectionTab,
			panelId: "connectionPanel",
		},
	];
	const [pane, setPane] = useState<RoomsSettingsTab>(
		tabs.some((candidate) => candidate.id === tab) ? tab : "session",
	);
	const [dm, setDm] = useState<DmMode>(savedDm);
	const serverGate = useServerGate();
	// One choice runs at a time whichever control asks: a second press, even in
	// the same turn, joins the one running.
	const [homeFrom, setHomeFrom] = useState<HomeChoosing>("select");
	const home = useAsyncAction(
		(_signal, id: Parameters<typeof session.chooseHomeDirectory>[0], from: HomeChoosing) => {
			setHomeFrom(from);
			return session.chooseHomeDirectory(id);
		},
		useLateRefusal(homeDirectoryRefused),
		// Its reason is drawn on the connection tab alone.
		pane === "connection",
	);
	const homeBusy = home.busy ? homeFrom : null;
	const chooseHome = (id: Parameters<typeof session.chooseHomeDirectory>[0], from: HomeChoosing) =>
		void home.run(id, from);
	const { save: saveDm, settling: dmSettling } = useFormSave(
		(next: DmMode) => session.applySettings({ dm: next }),
		connectionChoiceRefused,
		// Its reason is drawn on the connection tab alone.
		pane === "connection",
	);
	useModalDialog(
		dialog,
		() => requestCloseRef.current(),
		chosenTab,
		open,
		onExited,
		retain,
	);

	const requestCloseRef = useRef(() => {});
	const dirty = dm !== savedDm;
	const showConnection = () => {
		setPane("connection");
		browser.setSettingsTab("connection");
	};
	useChangeGroup("settings-direct-message", {
		dirty,
		discard: () => {
			setDm(savedDm);
			saveDm.clear();
		},
		settling: dmSettling,
		onShow: pane === "connection" ? null : showConnection,
	});
	// A tab's panel leaves with its tab, so a form that lives on the panel is
	// asked about first. The others open cards of their own.
	const selectPane = (next: RoomsSettingsTab) => {
		if (next === pane) return;
		commitments.request(() => {
			setPane(next);
			browser.setSettingsTab(next);
		}, { only: [BOT_LINK_GROUP, SERVER_ADDRESS_GROUP] });
	};
	const requestClose = () => {
		commitments.request(() => browser.closeSettings());
	};
	requestCloseRef.current = requestClose;
	const save = async (next: DmMode) => {
		if (next === savedDm) {
			browser.closeSettings();
			return;
		}
		// Reaching this browser through the relay needs a Rooms server to relay.
		if (next === "relay" && serverGate(serverNeedDm) == null) return;
		await saveDm.run(next);
	};

	const requestDmChange = (next: DmMode) => requestReload(() => save(next), { except: ["settings-direct-message"] });

	// One panel is in the document at a time, rather than two that take turns
	// being `display: none`.
	//
	// A panel laid out while it is hidden is laid out against whatever width the
	// engine has for it then, and the height that pass produces is not guaranteed
	// to be revisited when the panel is shown at the width it will actually
	// occupy. Mobile Safari kept one: the radio descriptions were measured
	// wrapping to three lines and painted wrapping to two, so the panel stood
	// forty pixels, two lines, taller than its own contents until any re-render
	// forced the measurement again. Mounted when it is selected, a panel's first
	// layout is its real one.
	return (
		<dialog
			ref={dialog}
			className="modal"
			aria-labelledby={titleId}
		>
			<ModalCard data-dir="home">
				<div className="modal-body">
					<SettingsHead
						titleId={titleId}
						title={settingsTitle}
						theme={theme}
						notifyOn={notifyOn}
						helpOpen={false}
						named={open}
						ops={anyOpsHeld(opsHeld)
							? {
								// Operations is its own page, so the control
								// navigates rather than layering: never pressed.
								open: false,
								onOpen: () =>
									commitments.request(() => browser.openOperations(), { leaving: "everything" }),
							}
							: undefined}
						closeId={open ? "settingsClose" : undefined}
						onClose={requestClose}
					>
						<Tabs
							tabs={tabs}
							selected={pane}
							labelledBy={titleId}
							chosenRef={chosenTab}
							onSelect={selectPane}
						/>
					</SettingsHead>
					{pane === "session" && (
						<div
							id="sessionPanel"
							role="tabpanel"
							aria-labelledby="sessionTab"
						>
							<ErrorBoundary part={settingsSessionTab}>
								<Suspense
									fallback={<LoadingSurface what={settingsSessionTab} layout="pane" now />}
								>
									<SessionSettings keepHistory={keepHistory} archiveTarget={archiveTarget} />
								</Suspense>
							</ErrorBoundary>
						</div>
					)}
					{pane === "holdings" && canAdminister && (
						<div
							id="holdingsPanel"
							role="tabpanel"
							aria-labelledby="holdingsTab"
						>
							<ErrorBoundary part={settingsHoldingsTab}>
								<Suspense
									fallback={<LoadingSurface what={settingsHoldingsTab} layout="pane" now />}
								>
									<Holdings archiveTarget={archiveTarget} />
								</Suspense>
							</ErrorBoundary>
						</div>
					)}
					{pane === "connection" && (
						<div
							id="connectionPanel"
							role="tabpanel"
							aria-labelledby="connectionTab"
						>
							<ErrorBoundary part={settingsConnectionTab}>
								<Suspense
									fallback={<LoadingSurface what={settingsConnectionTab} layout="pane" now />}
								>
									<ConnectionSettings
										dir={dir}
										home={{ why: home.why, busy: homeBusy, choose: chooseHome }}
										dm={{
											chosen: dm,
											saved: savedDm,
											dirty,
											busy: saveDm.busy,
											why: saveDm.why,
											choose: (next) => {
												setDm(next);
												saveDm.clear();
											},
											request: requestDmChange,
										}}
									/>
								</Suspense>
							</ErrorBoundary>
						</div>
					)}
				</div>
			</ModalCard>
		</dialog>
	);
}
