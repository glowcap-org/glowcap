// Help, as its own modal rather than a Settings tab: three tabs of its own,
// what Rooms is, how to write a message, and the protocol names for what the
// reader has been using.
//
// Settings leaves without an exit while this is up, the same reason
// Operations does: a dialog on a dialog is a shape neither the browser nor a
// screen reader handles well. The title row is the same one Settings uses, so the
// Help control stays on screen and can sit pressed while this layer is the
// one answering.

import { lazy, memo, Suspense, useEffect, useLayoutEffect, useRef, useState } from "react";
import type { Theme } from "../../../lib/view_state.ts";
import { useRoomsBrowser } from "../controller/browser.ts";
import { useHeldModal, useModalDialog } from "../modal.ts";
import { loadHelpPanel, loadKitchen } from "../chunks.ts";
import { DeferredSurface, LoadingSurface } from "../Loading.tsx";
import { SettingsHead } from "../settings/SettingsHead.tsx";
import { Button } from "../Button.tsx";
import { ModalForm } from "../ModalCard.tsx";
import { ErrorBoundary } from "../ErrorBoundary.tsx";
import { CopyField } from "../Copy.tsx";
import { type TabFace, Tabs } from "../Tabs.tsx";
import type { HelpTab } from "../store/projection.ts";
import {
	helpCopyBuild,
	helpKitchenBack,
	helpPartsCatalog,
	helpTabAbout,
	helpTabGlossary,
	helpTabWriting,
	helpTitle,
} from "../../../lib/text/help.ts";
import { useRoomsState } from "../hooks.ts";

const HelpPanel = lazy(loadHelpPanel);
const KitchenSink = lazy(() => loadKitchen().then((m) => ({ default: m.default })));

const tabs: readonly TabFace<HelpTab>[] = [
	{ id: "about", domId: "helpAboutTab", label: helpTabAbout, panelId: "helpAboutPanel" },
	{ id: "writing", domId: "helpWritingTab", label: helpTabWriting, panelId: "helpWritingPanel" },
	{ id: "glossary", domId: "helpGlossaryTab", label: helpTabGlossary, panelId: "helpGlossaryPanel" },
];

export const Help = memo(function Help(
	{ open, retain = false, theme, notifyOn, onLayer }: {
		open: boolean;
		retain?: boolean;
		theme: Theme;
		notifyOn: boolean;
		onLayer: (held: boolean) => void;
	},
) {
	const browser = useRoomsBrowser();
	const titleId = "helpTitle";
	const close = useRef<HTMLButtonElement>(null);
	const dialog = useRef<HTMLDialogElement>(null);
	const { held, onExited } = useHeldModal(open, retain);
	const [sink, setSink] = useState(false);
	useEffect(() => {
		if (!open && !retain) setSink(false);
	}, [open, retain]);
	useLayoutEffect(() => {
		onLayer(held);
		return () => onLayer(false);
	}, [held, onLayer]);
	useModalDialog(dialog, () => browser.closeHelp(), close, open, onExited, retain);
	// The store is the one authority on the tab, so a control that opens Help
	// on one and the tab bar itself cannot disagree.
	const pane = useRoomsState((state) => state.helpTab);
	const shown = tabs.find((tab) => tab.id === pane) ?? tabs[0];
	if (!held) return null;

	return (
		<dialog
			ref={dialog}
			className="modal"
			aria-labelledby={titleId}
		>
			<ModalForm
				className={sink ? "kitchen-card" : "help-card"}
				onSubmit={(event) => event.preventDefault()}
			>
				<div className="modal-body">
					<SettingsHead
						titleId={titleId}
						title={helpTitle}
						theme={theme}
						notifyOn={notifyOn}
						helpOpen
						named={open}
						closeId={open ? "helpClose" : undefined}
						closeRef={close}
						onClose={() => browser.closeHelp()}
					>
						{!sink && (
							<Tabs
								id="helpTabs"
								tabs={tabs}
								selected={pane}
								labelledBy={titleId}
								onSelect={(next) => browser.setHelpTab(next)}
							/>
						)}
					</SettingsHead>
					{sink
						? (
							<>
								<div className="actions" data-align="start">
									<Button id="kitchenBack" variant="quiet" onClick={() => setSink(false)}>
										{helpKitchenBack}
									</Button>
								</div>
								<ErrorBoundary part={helpPartsCatalog}>
									<DeferredSurface what={helpPartsCatalog} layout="catalog">
										<KitchenSink />
									</DeferredSurface>
								</ErrorBoundary>
							</>
						)
						: (
							<div
								id={shown.panelId}
								className="help-panel"
								role="tabpanel"
								aria-labelledby={shown.domId}
							>
								<ErrorBoundary part={shown.label}>
									<Suspense fallback={<LoadingSurface what={shown.label} layout="pane" />}>
										<HelpPanel tab={pane} onSecret={() => setSink(true)} />
									</Suspense>
								</ErrorBoundary>
							</div>
						)}
					<CopyField
						text={document.documentElement.dataset.uiBuild ?? null}
						label={helpCopyBuild}
					/>
				</div>
			</ModalForm>
		</dialog>
	);
});
