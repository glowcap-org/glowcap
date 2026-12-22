// The bots this person operates. Pasting a bot's operator link keeps it in the
// workspace, so the bot stays listed on every visit. The bot writes the link
// to `operator.link` in its directory, and whoever holds it answers every
// turn's questions and approvals and stops any turn, so the field reads like
// the other links this tab holds. Each row follows its bot at the brief depth
// for its name and whether it runs, and opens its list of open turns over
// Settings in the view a line's card opens.
import { lazy, Suspense, useState, useSyncExternalStore } from "react";
import { sturdyrefPlaceholder } from "../../../lib/text/controls.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import { liveLinePart } from "../../../lib/text/live_parts.ts";
import {
	holdingsBotAdd,
	holdingsBotEmpty,
	holdingsBotForget,
	holdingsBotHidden,
	holdingsBotLink,
	holdingsBotLinkHint,
	holdingsBotStopped,
	holdingsBotTitle,
	holdingsBotUnavailable,
} from "../../../lib/text/session_settings.ts";
import { Button } from "../Button.tsx";
import { loadLiveLine } from "../chunks.ts";
import { ErrorBoundary } from "../ErrorBoundary.tsx";
import { Field } from "../Field.tsx";
import { addressField } from "../field.ts";
import { useBotBearer } from "../hooks.ts";
import { Input } from "../Input.tsx";
import { LiveWaitingCard } from "../live/LiveWaiting.tsx";
import { Said } from "../Said.tsx";
import { BotLinkFailure, forgetBot, saveBot } from "../session/managed/bots.ts";
import { useManagedSession } from "../session/managed/context.tsx";

// A kept bot is drawn by the chunk that draws a line's live objects, which
// most visits to Settings never load. Until its link and that chunk are here,
// its line holds the card a line's object waits in, so the bot arriving
// changes nothing around it.
const KeptBotLine = lazy(() => loadLiveLine().then((m) => ({ default: m.KeptBotLine })));

/** One bot this workspace keeps, on one line with the act that forgets it. */
export function KeptBot(
	{ id, busy, onForget }: { id: string; busy: boolean; onForget?: (id: string) => void },
) {
	const link = useBotBearer(id);
	return (
		<li className="entry">
			<div className="entry-head kept-bot">
				{link === null ? <p className="hint">{holdingsBotUnavailable}</p> : (
					<div className="live-line">
						{link === undefined ? <LiveWaitingCard /> : (
							<ErrorBoundary part={liveLinePart}>
								<Suspense fallback={<LiveWaitingCard />}>
									<KeptBotLine link={link} />
								</Suspense>
							</ErrorBoundary>
						)}
					</div>
				)}
				{onForget && (
					<div className="actions">
						<Button variant="quiet" busy={busy} onClick={() => onForget(id)}>{holdingsBotForget}</Button>
					</div>
				)}
			</div>
		</li>
	);
}

export function BotOperator() {
	const session = useManagedSession();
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
					? <p className="hint">{holdingsBotHidden}</p>
					: <BotList key={mode} mayEdit={mode === "edit"} />}
			</div>
		</>
	);
}

function BotList({ mayEdit }: { mayEdit: boolean }) {
	const session = useManagedSession();
	const rows = () => session.current?.intent.bots;
	const bots = useSyncExternalStore(session.subscribe, rows, rows);
	const [typed, setTyped] = useState("");
	// The act under way: adding the pasted link, or forgetting a row.
	const [busy, setBusy] = useState<string | null>(null);
	const [why, setWhy] = useState("");
	const act = async (what: string, work: () => Promise<void>, done?: () => void) => {
		if (busy != null) return;
		setBusy(what);
		setWhy("");
		try {
			await work();
			done?.();
		} catch (error) {
			setWhy(error instanceof BotLinkFailure ? holdingsBotStopped(error.stopped) : refusalText(error));
		} finally {
			setBusy(null);
		}
	};
	const pasted = typed.trim();
	return (
		<>
			{bots == null || bots.length === 0 ? <p className="empty">{holdingsBotEmpty}</p> : (
				<ul className="entries">
					{bots.map((bot) => (
						<KeptBot
							key={bot.id}
							id={bot.id}
							busy={busy === bot.id}
							onForget={mayEdit ? (id) => void act(id, () => forgetBot(session, id)) : undefined}
						/>
					))}
				</ul>
			)}
			{mayEdit && (
				<form
					onSubmit={(event) => {
						event.preventDefault();
						if (pasted === "") return;
						void act("", () => saveBot(session, pasted), () => setTyped(""));
					}}
				>
					<Field id="botOperatorLink" label={holdingsBotLink} hint={holdingsBotLinkHint}>
						{(wiring) => (
							<Input
								id={wiring.id}
								{...addressField}
								value={typed}
								placeholder={sturdyrefPlaceholder}
								aria-describedby={wiring.describedBy}
								busy={busy === ""}
								onChange={(event) => setTyped(event.currentTarget.value)}
							/>
						)}
					</Field>
					<div className="actions">
						<Button type="submit" busy={busy === ""} disabled={pasted === "" || busy != null}>
							{holdingsBotAdd}
						</Button>
					</div>
				</form>
			)}
			{why !== "" && <Said kind="failure">{why}</Said>}
		</>
	);
}
