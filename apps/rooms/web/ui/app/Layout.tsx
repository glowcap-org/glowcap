// The whole page, and the only place that decides what each layout is showing.
//
// Every class on the containers below is derived here from the store, in one
// expression each. Nothing reads a class back: a class is output, never state, so
// no code asks a container what it shows, and crossing the breakpoint is just a
// different answer from `state.mobile`.

import * as state from "../state/all.ts";
import { Suspense, useCallback, useEffect, useLayoutEffect, useRef, useState } from "react";
import { useLocation } from "react-router";
import { useShallow } from "zustand/react/shallow";
import { useRoomsState, useRoomsStore } from "../state/use_state.ts";
import { useOpenSession } from "../state/app_acts.ts";
import { useVisualViewport } from "./viewport.ts";
import { Sidebar } from "../sidebar/Sidebar.tsx";
import { RailToggle } from "./RailToggle.tsx";
import { SurfaceScope } from "../controls/Menu.tsx";
import { Topbar } from "./Topbar.tsx";
import { SessionEffectNotice } from "../settings/recovery/SessionEffectNotice.tsx";
import { NameAsk } from "../cards/NameAsk.tsx";
import { ServerAsk } from "../setup/ServerAsk.tsx";
import { SessionLinkNotice } from "./SessionLinkNotice.tsx";
import { SessionPausedNotice } from "../chat/SessionPausedNotice.tsx";
import { Conversation } from "../chat/Conversation.tsx";
import { WritingProvider } from "../chat/writing.tsx";
import { Members } from "../chat/Members.tsx";
import { GoesWithPage } from "../behavior/commitment.tsx";
import { ErrorBoundary } from "../controls/ErrorBoundary.tsx";
import { Settings } from "../settings/Settings.tsx";
import { Help } from "../help/Help.tsx";
import { opsAddressOf } from "../state/operations/address.ts";
import { DirectoryCard } from "../cards/DirectoryCard.tsx";
import { MemberCard } from "../cards/MemberCard.tsx";
import { ConvCard } from "../cards/ConvCard.tsx";
import { ErrorDetail } from "../controls/ErrorDetail.tsx";
import { Viewer } from "../chat/viewer/Viewer.tsx";
import { Toasts } from "../controls/Toast.tsx";
import { dirWhere } from "../content/text.ts";
import { arriving } from "../behavior/lazy.ts";
import { loadOpsPage } from "../operations/loads.ts";
import { LoadingSurface, OneWait } from "../controls/Loading.tsx";
import { JoinFormProvider } from "../rooms/join_form.tsx";
import { DocumentTheme, DocumentTitle, ReadOnArrival } from "./tab_effects.tsx";
import { operationsLoadingNoun } from "../../../lib/text/settings.ts";

const OpsMain = arriving(loadOpsPage, (module) => module.OpsMain);

export function Layout() {
	useVisualViewport();
	// Only what the layout itself turns on. Everything drawn reads its own part of
	// the store, so a peer's keystroke, a join, or a line in another room rebuilds
	// nothing here.
	const view = useRoomsState(useShallow((all) => ({
		mobile: all.mobile,
		listScreen: all.listScreen,
		railOpen: all.railOpen,
		rosterOpen: all.rosterOpen,
		rosterSheet: all.rosterSheet,
		activeKey: all.activeKey,
	})));
	const conv = useRoomsState(state.activeConvOf);
	// The colour the chat side is drawn in, which is the colour the rail row that
	// opened it wears. With nothing open there is no directory to name, which is
	// the same "unknown" the join card wears when it is aimed at an address this
	// tab does not hold, and it lets the bar keep its stripe on the way in.
	const mark = useRoomsState((all) =>
		conv === null ? "unknown" : dirWhere(conv.dir, all.homeDirectory, all.dirs).mark
	);
	const store = useRoomsStore();
	// Where the address stands: on /ops the content cell shows the operations
	// surface instead of the conversation, and the rest of the shell stays
	// exactly what it was.
	const path = useLocation().pathname;
	const ops = opsAddressOf(path);
	const mobile = view.mobile;
	const openSession = useOpenSession();
	// Each layout reads its own field, so neither has to be told what the other
	// did and crossing between them needs no repair.
	const railShown = state.railShown(view);
	const room = conv?.type === "room" ? conv : null;
	const rosterSheet = mobile && !ops.on && room !== null && view.rosterSheet;
	const rosterShown = mobile ? rosterSheet : view.rosterOpen;
	const rosterKey = conv?.key ?? null;
	const railSurface = ops.on ? path : rosterKey ?? "/";
	const [railPress, setRailPress] = useState<string | null>(null);
	const railMotion = !mobile && railPress === railSurface;
	const toggleRail = useCallback(() => {
		state.showRail(store, !railShown);
		if (!mobile) setRailPress(railSurface);
	}, [mobile, store, railShown, railSurface]);
	const [rosterPress, setRosterPress] = useState<{ key: string | null; shown: boolean } | null>(null);
	const rosterMotion = !mobile && !ops.on && rosterPress?.key === rosterKey && rosterPress.shown === view.rosterOpen;
	const toggleRoster = useCallback(() => {
		const shown = !rosterShown;
		state.showRoster(store, shown);
		if (!mobile) setRosterPress({ key: rosterKey, shown });
	}, [mobile, store, rosterKey, rosterShown]);
	useLayoutEffect(() => {
		if (rosterPress !== null && !rosterMotion) setRosterPress(null);
	}, [rosterMotion, rosterPress]);
	useLayoutEffect(() => {
		if (railPress !== null && !railMotion) setRailPress(null);
	}, [railMotion, railPress]);
	useLayoutEffect(() => {
		if (mobile && view.rosterSheet && !rosterSheet) state.closeRosterSheet(store);
	}, [mobile, store, rosterSheet, view.rosterSheet]);

	// Native dialogs own their Escape lifecycle. This chain covers the two
	// responsive layers that are part of the application layout rather than
	// dialogs. The rail's "+" fields consume their own Escape first.
	useEffect(() => {
		if (!mobile) return;
		const onKey = (e: KeyboardEvent) => {
			if (e.key !== "Escape" || e.defaultPrevented || document.querySelector("dialog[open]")) return;
			if (rosterSheet) {
				state.closeRosterSheet(store);
				document.getElementById("membersToggle")?.focus({ preventScroll: true });
			} else if (view.listScreen) {
				state.showRail(store, false);
				document.getElementById("roomsRailToggle")?.focus({ preventScroll: true });
			}
		};
		addEventListener("keydown", onKey);
		return () => removeEventListener("keydown", onKey);
	}, [store, mobile, rosterSheet, view.listScreen]);

	// Opening the list makes the conversation inert. If focus was in it, the
	// rail's own hide control is the named way back, `#cover` is a tap target,
	// not a third tab stop.
	const workareaHadFocus = useRef(false);
	useLayoutEffect(() => {
		if (!mobile || !view.listScreen) return;
		const active = document.activeElement;
		if (active?.closest(".workarea") || (active === document.body && workareaHadFocus.current)) {
			document.getElementById("roomsRailToggle")?.focus({ preventScroll: true });
		}
		workareaHadFocus.current = false;
	}, [mobile, view.listScreen]);

	// Leave persists `none` and reloads. That write can notify this tree before
	// the document unloads. Every hook above has already run, so drawing nothing
	// is not a crash card and not a change in hook order. The cover is already up.
	if (openSession.kind === "none") return null;

	const appClass = ["app"];
	if (!view.railOpen) appClass.push("rooms-hidden");
	if (mobile && view.listScreen) appClass.push("show-list");
	if (rosterSheet) appClass.push("members-open");
	// Something is over the page. Each overlay above says which one it is, for
	// the rules that draw it; this says only that one is up, which is all the
	// page needs to know to hold still underneath. A new overlay adds itself
	// here and inherits that without going looking for what covering entails:
	// `settings.css`, beside the cover's own paint, decides what the page does.
	const over = mobile && (view.listScreen || rosterSheet);
	if (over) appClass.push("covered");
	// The member column is the wide layout's preference, with a room open or
	// none yet, and a direct line has no roster to show at all. The phone always
	// leaves the column expanded here and uses the sheet instead, which
	// `members-open` above drives.
	const noMembers = ops.on || conv?.type === "dm" || conv?.type === "directory" ||
		(!mobile && !view.rosterOpen);

	return (
		<div
			className={appClass.join(" ")}
			data-rail-motion={railMotion || undefined}
			onTransitionEnd={(event) => {
				if (event.target === event.currentTarget && event.propertyName === "--rooms-rail-size") {
					setRailPress(null);
				}
			}}
		>
			<DocumentTitle ops={ops.on} />
			<DocumentTheme />
			<ReadOnArrival />
			<RailToggle shown={railShown} mobile={mobile} onToggle={toggleRail} />
			<JoinFormProvider shown={conv === null && !ops.on}>
				<div className="sidebar-slot">
					<Sidebar
						activeKey={ops.on ? null : view.activeKey}
						railShown={railShown}
					/>
				</div>
				<SurfaceScope hidden={mobile && view.listScreen} returnTo="roomsRailToggle">
					<div
						className="workarea"
						data-dir={ops.on ? "unknown" : mark}
						inert={mobile && view.listScreen ? true : undefined}
						onFocusCapture={(event) => {
							if (event.currentTarget.contains(event.target)) workareaHadFocus.current = true;
						}}
						onBlurCapture={(event) => {
							if (event.relatedTarget !== null && !event.currentTarget.contains(event.relatedTarget)) {
								workareaHadFocus.current = false;
							}
						}}
					>
						<WritingProvider conv={conv}>
							<Topbar
								conv={conv}
								ops={ops.on}
								railShown={railShown}
								rosterShown={rosterShown}
								onToggleRoster={toggleRoster}
							/>
							{(conv !== null || ops.on) && <SessionPausedNotice />}
							<SessionLinkNotice />
							<SessionEffectNotice />
							<ServerAsk />
							<NameAsk />
							<div
								className={noMembers ? "content no-members" : "content"}
								id="content"
								data-roster-motion={rosterMotion || undefined}
								onTransitionEnd={(event) => {
									if (
										event.target === event.currentTarget &&
										event.propertyName === "grid-template-columns"
									) {
										setRosterPress(null);
									}
								}}
							>
								<GoesWithPage value>
									{ops.on
										? (
											<ErrorBoundary part="operations" over={path}>
												<OneWait at={path}>
													<Suspense
														fallback={
															<LoadingSurface
																what={operationsLoadingNoun}
																layout="page"
															/>
														}
													>
														<OpsMain segment={ops.segment} page={ops.page} />
													</Suspense>
												</OneWait>
											</ErrorBoundary>
										)
										: (
											<>
												<Conversation conv={conv} />
												<ErrorBoundary part="member list" over={conv?.key}>
													<div
														className="roster-slot"
														inert={mobile ? !rosterSheet : noMembers}
													>
														<Members conv={room} shown={!noMembers && rosterShown} />
													</div>
												</ErrorBoundary>
											</>
										)}
								</GoesWithPage>
							</div>
						</WritingProvider>
					</div>
				</SurfaceScope>
			</JoinFormProvider>
			<div
				id="cover"
				aria-hidden="true"
				onClick={() => {
					if (!mobile) return;
					if (rosterSheet) state.closeRosterSheet(store);
					else if (view.listScreen) state.showRail(store, false);
				}}
			/>
			<Settings />
			<Help />
			<DirectoryCard />
			<MemberCard />
			<ErrorDetail />
			<ConvCard />
			<Viewer />
			<Toasts />
		</div>
	);
}
