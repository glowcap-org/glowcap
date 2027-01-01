// The bots this person operates. Pasting a bot's operator link keeps it in the
// workspace, so the bot stays listed on every visit. The bot writes the link
// to `operator.link` in its directory, and whoever holds it answers every
// turn's questions and approvals and stops any turn, so the field reads like
// the other links this tab holds. Each row follows its bot at the brief depth
// for its name and whether it runs, and opens its list of open turns over
// Settings in the view a line's card opens.
import { botAddRefused, botForgetRefused } from "../../../lib/text/holdings.ts";
import { Suspense, useCallback, useRef, useState, useSyncExternalStore } from "react";
import { sturdyrefPlaceholder } from "../../../lib/text/controls.ts";
import { sessionNotices } from "../../../lib/text/session_notices.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import { liveLinePart } from "../../../lib/text/live_parts.ts";
import {
	holdingsBotAdd,
	holdingsBotEmpty,
	holdingsBotForget,
	holdingsBotForgetAsk,
	holdingsBotForgetLabel,
	holdingsBotForgetSay,
	holdingsBotHidden,
	holdingsBotKeep,
	holdingsBotLink,
	holdingsBotLinkHint,
	holdingsBotStopped,
	holdingsBotTitle,
	holdingsBotUnavailable,
} from "../../../lib/text/session_settings.ts";
import { useAsyncAction } from "../behavior/async_action.ts";
import { Button } from "../controls/Button.tsx";
import { arriving } from "../behavior/lazy.ts";
import { loadLiveLine } from "../live/loads.ts";
import { useChangeGroup, useUnsavedForm } from "../behavior/commitment.tsx";
import { Confirm } from "../controls/Confirm.tsx";
import { ErrorBoundary } from "../controls/ErrorBoundary.tsx";
import { Field } from "../controls/Field.tsx";
import { addressField } from "../behavior/field.ts";
import { useAskedAction, useLateRefusal } from "../behavior/late_refusal.ts";
import { Input } from "../controls/Input.tsx";
import { LiveWaitingCard } from "../live/LiveWaiting.tsx";
import { useAskAgain } from "../rooms/KeptLink.tsx";
import { ReadRefused } from "../controls/ReadRefused.tsx";
import { Said } from "../controls/Said.tsx";
import { BotLinkFailure, forgetBot, saveBot } from "../session/bots.ts";
import { useSession } from "../session/context.tsx";
import { coordinate } from "../session/model.ts";
import type { RoomsSession } from "../session/session.ts";
import { type SessionFact, useSessionFact } from "../rooms/session_fact.ts";
import { BOT_LINK_GROUP } from "../behavior/change_groups.ts";

// A kept bot is drawn by the chunk that draws a line's live objects, which
// most visits to Settings never load. Until its link and that chunk are here,
// its line holds the card a line's object waits in, so the bot arriving
// changes nothing around it.
const KeptBotLine = arriving(loadLiveLine, (module) => module.KeptBotLine);

/** The operator link the bot row `id` holds, or null while the session has
 * no such row or this view may not show links. */
async function botBearer(session: RoomsSession, id: string): Promise<string | null> {
	const row = session.current?.intent.bots?.find((bot) => bot.id === id);
	if (row == null || !session.permits("shareCustody")) return null;
	return await session.request((workspace) => workspace.custodyRecipe(coordinate("botOperator", row.link)));
}

/** The operator link a saved bot row holds. */
function useBotBearer(id: string): SessionFact {
	const session = useSession();
	const load = useCallback(() => botBearer(session, id), [session, id]);
	return useSessionFact(
		load,
		() => session.current?.intent.bots?.find((row) => row.id === id)?.link,
		sessionNotices.capabilityExport,
	);
}

/** One bot this workspace keeps, on one line with the act that forgets it. */
export function KeptBot(
	{ id, onForget }: { id: string; onForget?: (id: string) => Promise<void> },
) {
	const link = useBotBearer(id);
	const line = useRef<HTMLDivElement>(null);
	const again = useAskAgain(link, () => line.current);
	const { asking, ask, act: forget, question } = useAskedAction(async () => await onForget?.(id), botForgetRefused);
	return (
		<li className="entry">
			<div className="entry-head kept-bot">
				{link.none
					? <p className="hint">{holdingsBotUnavailable}</p>
					: link.refused != null
					? <ReadRefused why={link.refused} reading={link.reading} again={again} />
					: (
						<div className="live-line" ref={line} tabIndex={-1}>
							{link.value == null ? <LiveWaitingCard /> : (
								<ErrorBoundary part={liveLinePart}>
									<Suspense fallback={<LiveWaitingCard />}>
										<KeptBotLine link={link.value} />
									</Suspense>
								</ErrorBoundary>
							)}
						</div>
					)}
				{onForget && !asking && (
					<div className="actions">
						<Button id={`botForgetAsk-${id}`} variant="quiet" onClick={() => ask(true)}>
							{holdingsBotForgetAsk}
						</Button>
					</div>
				)}
			</div>
			{onForget && asking && (
				<>
					<Confirm
						label={holdingsBotForgetLabel}
						say={holdingsBotForgetSay}
						keep={holdingsBotKeep}
						commit={holdingsBotForget}
						{...question}
					/>
					{forget.why !== "" && <Said kind="failure">{forget.why}</Said>}
				</>
			)}
		</li>
	);
}

export function BotOperator() {
	const session = useSession();
	const permission = () => {
		if (!session.permits("shareCustody")) return "hidden";
		return session.permits("replaceWorkspace") ? "edit" : "read";
	};
	const mode = useSyncExternalStore(session.subscribe, permission, permission);
	return (
		<>
			<h3 className="well-title overline" id="botOperatorLegend">{holdingsBotTitle}</h3>
			<div className="group well" role="group" aria-labelledby="botOperatorLegend">
				{mode === "hidden"
					? <p className="hint guidance">{holdingsBotHidden}</p>
					: <BotList key={mode} mayEdit={mode === "edit"} />}
			</div>
		</>
	);
}

function BotList({ mayEdit }: { mayEdit: boolean }) {
	const session = useSession();
	const rows = () => session.current?.intent.bots;
	const bots = useSyncExternalStore(session.subscribe, rows, rows);
	const [typed, setTyped] = useState("");
	const add = useAsyncAction(async (_signal, link: string) => {
		try {
			await saveBot(session, link);
			setTyped("");
			return;
		} catch (error) {
			return error instanceof BotLinkFailure ? holdingsBotStopped(error.stopped) : refusalText(error);
		}
	}, useLateRefusal(botAddRefused));
	// Adding runs on when its field is left, so only a link nobody has sent is
	// asked about. A reload would still stop it.
	useUnsavedForm(typed !== "");
	useChangeGroup(BOT_LINK_GROUP, {
		dirty: typed !== "" && !add.busy,
		discard: () => {
			setTyped("");
			add.clear();
		},
	});
	const pasted = typed.trim();
	return (
		<>
			{bots == null || bots.length === 0 ? <p className="empty">{holdingsBotEmpty}</p> : (
				<ul className="entries">
					{bots.map((bot) => (
						<KeptBot
							key={bot.id}
							id={bot.id}
							onForget={mayEdit ? (id) => forgetBot(session, id) : undefined}
						/>
					))}
				</ul>
			)}
			{mayEdit && (
				<form
					className="group"
					onSubmit={(event) => {
						event.preventDefault();
						if (pasted !== "") void add.run(pasted);
					}}
				>
					<Field id="botOperatorLink" label={holdingsBotLink} hint={holdingsBotLinkHint} said={add.why}>
						{(wiring) => (
							<Input
								id={wiring.id}
								{...addressField}
								value={typed}
								placeholder={sturdyrefPlaceholder}
								aria-describedby={wiring.describedBy}
								aria-invalid={wiring.invalid}
								busy={add.busy}
								onChange={(event) => {
									setTyped(event.currentTarget.value);
									add.clear();
								}}
							/>
						)}
					</Field>
					<div className="actions">
						<Button type="submit" busy={add.busy} disabled={pasted === ""}>
							{holdingsBotAdd}
						</Button>
					</div>
				</form>
			)}
		</>
	);
}
