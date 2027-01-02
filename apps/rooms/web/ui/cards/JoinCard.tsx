// The card the page opens with, and the one it comes back to when you leave a
// room without entering another.
//
// React owns the form's wait. The opening owns acquisition and retains dispatched
// work after cancellation, so stopping releases the fields immediately without
// discarding a receipt or selecting a late answer.

import { invariant } from "../../../lib/invariant.ts";
import { useActionWait } from "../controls/ActionFeedback.tsx";
import { activeRefusal, admissionRefusal, remaining } from "../state/action_refusals.ts";
import { joinRefusalKeys } from "../state/joining/refused_joins.ts";
import { useSayJoinLate } from "./join_late.ts";
import { memo, useActionState, useContext, useEffect, useRef, useState } from "react";
import { SurfaceShown, withCleanup } from "../behavior/async_action.ts";
import { avatarLabel, fieldOptional } from "../../../lib/text/controls.ts";
import { LocalRefusal, refusalText } from "../../../lib/text/failure.ts";
import { MAX_NICK, MAX_ROOM } from "../../../lib/generated/application_data.ts";
import { tooLong } from "../../../lib/text/directory.ts";
import { saidSession } from "../state/rooms/directory.ts";
import { MAKE_HOME_FIELD, MakeHomeChoice } from "./MakeHomeChoice.tsx";
import { identifierField } from "../behavior/field.ts";
import { useAppActs } from "../state/app_acts.ts";
import { useSessionActs } from "../session/acts.ts";
import { useRoomsState, useRoomsStore, useSessionPermission } from "../state/use_state.ts";
import { useCardHeight } from "../controls/card_height.ts";
import { useSuggest } from "../controls/Suggest.tsx";
import { Avatar } from "../controls/Avatar.tsx";
import { readTrouble } from "../server/server_probe.ts";
import { Button } from "../controls/Button.tsx";
import { CopyError } from "../controls/Copy.tsx";
import { TextLine } from "../controls/TextLine.tsx";
import { useTextArrival } from "../behavior/text_arrival.ts";
import { useAtRest, useWhileRunning } from "../behavior/presentation.ts";
import { nextRoomPreset } from "../../../lib/room/policy.ts";
import {
	destinationName,
	JOIN_DEFAULT_ROOM,
	joinLead,
	joinMark,
	joinName,
	joinNickTarget,
	joinRefusalTarget,
	type JoinResolution,
	joinRoomOffers,
	looksLikeRoomLink,
	resolveJoin,
	roomLinkDestination,
	submittedRoomDestination,
	typedRoomLink,
} from "../state/joining/joining.ts";
import { useJoinPlace } from "../rooms/join_form.tsx";
import { heldName, type JoinName, joinNickAvailability, ownJoinNick } from "../state/joining/join_nick.ts";
import { NICK_TAKEN, NO_SERVER } from "../../../lib/error_codes.ts";
import { JoinField, JoinPrefix } from "./JoinField.tsx";
import { JoinAddress, JoinAddressHint } from "./JoinAddress.tsx";
import { JoinActs, WATCH_FIELD } from "./JoinActs.tsx";
import { JoinFeedback } from "./JoinFeedback.tsx";
import { Field } from "../controls/Field.tsx";
import { MenuLayer } from "../controls/Menu.tsx";
import { roomMarkGlyph } from "../rooms/room_mark.tsx";
import {
	joinAccessFixedLabel,
	joinAccessLabel,
	joinAddressLabel,
	joinBrowseLiveRooms,
	joinCallIt,
	joinInstead,
	joinLeadReadOnly,
	joinLinkLabel,
	joinNeedsAddress,
	joinNeedsAddressNoDirectory,
	joinNeedsAddressServerAsked,
	joinNeedsAddressServerQuiet,
	joinNeedsName,
	joinNickAside,
	joinNickBlank,
	joinNickHeld,
	joinNickHint,
	joinNickLabel,
	joinNickTakenInRoom,
	joinNickTakenOnDirectory,
	joinNotAnAddress,
	joinNotARoomLink,
	joinOwnDirectory,
	joinTitleConnect,
	joinTitleCreate,
	joinTitleJoin,
	joinTitleJoinOrOpen,
	joinTitleJoinOrWatch,
	joinTitleOpen,
	joinTitleWatch,
	roomFieldLabel,
} from "../../../lib/text/join.ts";
import { Said } from "../controls/Said.tsx";
import { nickRefusal, suggestedNickname } from "../rust/application.ts";
import { useUnsavedForm } from "../behavior/commitment.tsx";
import { JOIN_FORM } from "../behavior/change_groups.ts";
import { type JoinError, movedOn, stillAsked, type Waits } from "./join_card_error.ts";
import { answers as heldAnswers, joinAnswersStanding, SPENT_JOIN } from "../state/joining/reaching.ts";

const needsInvitation = refusalText(new LocalRefusal("needs-invitation"));

/** The card is titled by what its buttons do. */
const ACT_TITLES = { connect: joinTitleConnect, create: joinTitleCreate, open: joinTitleOpen } as const;
const WAY_TITLES = { act: joinTitleJoin, watch: joinTitleWatch, both: joinTitleJoinOrWatch } as const;
const HELD_TITLES = { act: joinTitleJoin, watch: joinTitleOpen, both: joinTitleJoinOrOpen } as const;

function nickTargetKey(target: ReturnType<typeof joinNickTarget>): string | null {
	return target === null ? null : JSON.stringify([target.directory, target.link, target.room.toLowerCase()]);
}

export const JoinCard = memo(function JoinCard() {
	const canInteract = useSessionPermission("interactWorkspace");
	const app = useAppActs();
	const acts = useSessionActs();
	const server = useRoomsState((state) => state.server);
	const dirs = useRoomsState((state) => state.dirs);
	const { destinations: directoryContext, form: shownForm } = useJoinPlace();
	invariant(shownForm != null, "the join card is up without its form");
	const { answers, resolved } = shownForm;
	const homeDirectory = directoryContext.home;
	const room = answers.room.value;
	const address = answers.address.value;
	const roomPreset = answers.roomPreset.value;
	useUnsavedForm(
		[answers.room, answers.address, answers.nick].some(({ value, from }) => from === "edited" && value !== ""),
		JOIN_FORM,
	);
	const conversations = useRoomsState((state) => state.convs);
	const members = useRoomsState((state) => state.members);
	const defaultDirectoryAddress = directoryContext.defaultDirectory?.address ?? null;
	// A blank address means the home directory, or the page's own when there is
	// no home. With neither, the address is the one answer that names anything.
	const addressRequired = defaultDirectoryAddress == null;
	const home = homeDirectory == null ? undefined : dirs.get(homeDirectory);
	const homeAway = home != null && saidSession(home) === "disconnected";
	const served = directoryContext.served;
	const asLink = typedRoomLink(address, room) !== null;
	// What the world says about what has been asked for. Resolved on every
	// render and never written back: the reader's own standing outlives a
	// directory that happens to hold the name, and comes back the moment they
	// point somewhere else. The rail's own control reads this same answer, so
	// the two cannot disagree about one question.
	const { standing } = resolved;
	const wantedRoom = room.trim() || JOIN_DEFAULT_ROOM;
	const store = useRoomsStore();
	// Read from the destination a submit would ask for, so a wait filed under it
	// is found again.
	const refusalTarget = (address: string, room: string, { fixed }: JoinResolution) => {
		const asked = submittedRoomDestination(address, room, answers.room.from, fixed, roomPreset);
		const target = joinRefusalTarget(asked, directoryContext, acts.directoryId);
		return { ...target, name: joinName(asked) };
	};
	const joinTarget = refusalTarget(address, room, resolved);
	const wait = useActionWait(joinRefusalKeys(joinTarget.directory, joinTarget.room));
	const nickTarget = joinNickTarget(address, room, directoryContext, acts.directoryId);
	const directoryAimedAt = nickTarget === null ? undefined : dirs.get(nickTarget.directory);
	// The name its directory already knows the reader by stands in the field
	// until they change it. An empty field asks for none.
	const ownName = heldName(directoryAimedAt);
	const nick = resolved.act === "open" || answers.nick.from === "default" ? ownName : answers.nick.value;
	const availabilityOf = (nick: string, target: ReturnType<typeof joinNickTarget>) => {
		const directory = target === null ? undefined : dirs.get(target.directory);
		return joinNickAvailability(
			nick,
			target,
			ownJoinNick(directory),
			target === null ? null : [...(directory?.dmablePeers.values() ?? [])].map((peer) => peer.name),
			conversations,
			members,
		);
	};
	const halt = useRef<AbortController | null>(null);
	const asking = useRef(false);
	const shown = useContext(SurfaceShown);
	useEffect(() => () => halt.current?.abort(), []);
	const submit = async (form: FormData): Promise<JoinError | Waits> => {
		const run = new AbortController();
		halt.current = run;
		let failureField: "address" | "form" = "form";
		return await withCleanup<JoinError | Waits>(async () => {
			const typed = (field: string) => String(form.get(field) ?? "");
			const typedText = typed("joinAddressField");
			const typedNick = typed("nick");
			const typedRoom = typed("room");
			const reach = { home: form.get(MAKE_HOME_FIELD) === "on", signal: run.signal };
			if (addressRequired && typedText.trim() === "") {
				// A blank address names the home directory, and this page has none to
				// mean: with no Rooms server there is none to come, and with one the
				// server has not answered. Either way the field is what the reader
				// fills, so the refusal stands on it rather than asking for a server.
				return {
					field: "address",
					text: server == null
						? joinNeedsAddress
						: server.read == null
						? joinNeedsAddressServerAsked
						: readTrouble(server.read) == null
						? joinNeedsAddressNoDirectory
						: joinNeedsAddressServerQuiet,
				};
			}
			// What was typed is judged here, where it entered, before any act.
			// Resolving it belongs to the address: even an unexpected classifier
			// failure is answered on the field whose value could not be read.
			failureField = "address";
			const linked = typedRoomLink(typedText, typedRoom);
			if (linked !== null && roomLinkDestination(linked.link, linked.label) === null) {
				return { field: "address", text: joinNotARoomLink };
			}
			if (linked === null && typedText.trim() !== "" && acts.directoryId(typedText.trim()) == null) {
				return { field: "address", text: joinNotAnAddress };
			}
			// The submitted address decides the act, not the flag from the render that
			// built this closure: Connect is reaching that address, and a refusal has
			// to land on it rather than on the join the button is not performing.
			const submitted = resolveJoin(
				{
					...answers,
					address: { ...answers.address, value: typedText },
					room: { ...answers.room, value: typedRoom },
					nick: { ...answers.nick, value: typedNick },
				},
				{ convs: conversations, dirs },
				directoryContext,
				acts.directoryId,
			);
			failureField = submitted.act === "connect" ? "address" : "form";
			const watching = submitted.watches && (typedNick === "" || form.has(WATCH_FIELD));
			if (submitted.held != null && (watching || submitted.act === "open")) {
				await app.showActiveConversation(acts.showConv(submitted.held.key));
				app.editJoin(SPENT_JOIN);
				return null;
			}
			// Nothing else on the card can let the reader in, so no name is asked.
			if (submitted.invited) return { field: "room", text: needsInvitation };
			const goesBy: JoinName = watching || typedNick === ""
				? { kind: "none" }
				: { kind: "exact", name: typedNick };
			if (goesBy.kind === "exact") {
				const text = typedNick.length > MAX_NICK
					? tooLong("name", MAX_NICK, "characters")
					: nickRefusal(typedNick);
				if (text != null) return { field: "nick", text, forNick: typedNick };
			} else if (!watching && submitted.act !== "connect") {
				return { field: "nick", text: joinNeedsName, forNick: "" };
			}
			if (submitted.act === "connect") {
				const { directory, room } = refusalTarget(typedText, typedRoom, submitted);
				const waits = joinRefusalKeys(directory, room);
				const waited = activeRefusal(store.get().actionRefusals, waits);
				const why = await acts.reachDirectory(typedText, goesBy, reach);
				if (run.signal.aborted) return null;
				// A wait is said over the button with its countdown, once. A refusal
				// that names no time is said on the address.
				const waiting = activeRefusal(store.get().actionRefusals, waits);
				if (waiting !== waited && remaining(waiting) > 0) return { keeps: null };
				if (why !== "") return { field: "address", text: why, connecting: true };
				// Acquisition saves the choice before registration settles. Keep
				// explicit intent through the room question and clear it after join.
				return null;
			}
			const roomDestination = submittedRoomDestination(
				typedText,
				typedRoom,
				answers.room.from,
				submitted.fixed,
				roomPreset,
			);
			if (roomDestination.room.length > MAX_ROOM) {
				return { field: "room", text: tooLong("room name", MAX_ROOM, "characters") };
			}
			const target = joinNickTarget(
				roomDestination.address,
				roomDestination.room,
				directoryContext,
				acts.directoryId,
			);
			const targetKey = nickTargetKey(target);
			const availability = availabilityOf(typedNick, target);
			if (!watching && availability.kind === "taken") {
				return {
					field: "nick",
					text: knownNickTakenText(availability.source),
					forNick: typedNick,
					forTarget: targetKey,
					suggestion: availability.suggestion,
				};
			}
			const standing = joinAnswersStanding(store);
			const outcome = await acts.join(roomDestination, goesBy, reach);
			// The room it opens takes this card away, which gives the run up after
			// it landed. Its answers are spent all the same, unless the reader is
			// already typing others.
			if (outcome.ok && (!run.signal.aborted || standing())) {
				app.editJoin(SPENT_JOIN);
			}
			if (run.signal.aborted) return null;
			if (!outcome.ok) {
				if (outcome.code === NICK_TAKEN) {
					const after = joinNickAvailability(typedNick, target, null, null, conversations, members);
					return {
						field: "nick",
						text: outcome.text,
						forNick: typedNick,
						forTarget: targetKey,
						suggestion: after.kind === "taken" ? after.suggestion : suggestedNickname(typedNick),
					};
				}
				// A refusal the directory filed is said over the button, and a page
				// with no server asks for one.
				if (admissionRefusal(outcome.failure) != null) return { keeps: null };
				if (outcome.text === "" || outcome.code === NO_SERVER) return null;
				return { field: "form", text: outcome.text };
			}
			return null;
		}, () => {
			if (halt.current === run) halt.current = null;
		}, (err) => {
			if (run.signal.aborted) return null;
			const text = refusalText(err);
			return { field: failureField, text };
		});
	};
	const sayLate = useSayJoinLate();
	const [error, join, joining] = useActionState(async (_: JoinError, form: FormData): Promise<JoinError> => {
		const answer = await submit(form).finally(() => asking.current = false);
		if (answer === null) return null;
		const asked = { address, room, nick: answers.nick.value };
		const held = heldAnswers(store);
		const now = { address: held.address.value, room: held.room.value, nick: held.nick.value };
		if ("keeps" in answer) {
			sayLate(null, joinTarget, movedOn({ field: "form", text: "" }, asked, now));
			return answer.keeps;
		}
		sayLate(answer.text, joinTarget, movedOn(answer, asked, now));
		return { ...answer, asked };
	}, null);
	// The card asks one question at a time. While `resolveJoin` says to connect,
	// it asks for the directory first and the room after.
	//
	// One control either way. A second button beside the submit would be two
	// controls for one question, and a reader would have to work out which of
	// them their typing was for.
	//
	// The room a press makes is listed before the press is answered, so the card
	// goes on naming the act it is doing.
	const act = useWhileRunning(resolved.act, joining);
	const ways = useWhileRunning(!resolved.watches ? "act" : nick === "" ? "watch" : "both", joining);
	const [watching, setWatching] = useState(false);
	const reaching = act === "connect";
	const held = useWhileRunning(resolved.held !== null, joining);
	const offered = act === "join" ? (held ? HELD_TITLES : WAY_TITLES)[ways] : ACT_TITLES[act];
	const rested = useAtRest(offered, room + nick);
	const title = joining ? offered : rested;
	const titleRef = useTextArrival<HTMLHeadingElement>(title);
	const standingError = error !== null && stillAsked(error, { address, room, nick: answers.nick.value }, reaching)
		? error
		: null;
	const field = useRef<HTMLInputElement>(null);
	const pressed = useRef<HTMLButtonElement>(null);
	const aimedAt = acts.directoryId(address.trim());
	// Offered while the join or connect about to run is what brings in the
	// directory, and kept until that settles.
	const offersHome = useWhileRunning(
		!asLink && address.trim() !== "" && aimedAt !== homeDirectory && (homeDirectory == null || homeAway) &&
			(aimedAt == null || dirs.get(aimedAt)?.session !== "connected"),
		joining,
	);
	const nickAvailability = act === "open" ? { kind: "unknown" } as const : availabilityOf(nick, nickTarget);
	const refusedNick = act !== "open" && error?.field === "nick" &&
			(error.forNick === undefined ||
				(error.forNick === nick &&
					(error.forTarget === undefined || error.forTarget === nickTargetKey(nickTarget))))
		? error
		: null;
	const nickSuggestion = refusedNick?.suggestion ??
		(nickAvailability.kind === "taken" ? nickAvailability.suggestion : null);
	const nickNotice = refusedNick?.text ??
		(nickAvailability.kind === "taken" ? knownNickTakenText(nickAvailability.source) : null);
	// The same names the rail's room panel offers, because this field and that
	// one name one room: they share a draft and a lock, and offering in one and
	// not the other would make the same words behave differently depending on
	// which half of the pair the reader happened to be typing in.
	//
	// Rooms on the directory this card is aimed at, which moves with the address
	// above: a name advertised somewhere else would open a different room.
	const roomOffers = joinRoomOffers(address, room, dirs, directoryContext, acts.directoryId);
	// The box the list of room names is measured from, and the layer it is drawn
	// in. Its own, not the address menu's: the two can be open at once.
	const roomWrap = useRef<HTMLDivElement>(null);
	const roomOffered = useRef<HTMLDivElement>(null);
	const suggest = useSuggest({
		id: "room",
		label: standing == null ? joinCallIt : roomFieldLabel(standing),
		offers: roomOffers,
		value: room,
		sigil: "#",
		onTake: (name) => {
			app.editJoin({ room: name });
			field.current?.focus();
		},
	});

	const form = useRef<HTMLFormElement>(null);
	useCardHeight(form, true);

	return (
		<div className="join-wrap" id="joinScreen">
			<form
				id="joinForm"
				className="join"
				ref={form}
				data-dir={joinMark(act, nickTarget?.directory ?? null, dirs, directoryContext)}
				action={join}
				// Enter here or in the sidebar while a join runs is the same
				// press. Queued behind it, it could make a second room. A wait
				// this card shows needs no press. Under the phone's list nothing
				// shows it, so the press is answered there without being sent.
				onSubmit={(event) => {
					const watches = ways === "watch" ||
						new FormData(event.currentTarget, pressedWith(event)).has(WATCH_FIELD);
					// Opening a room this tab holds asks its directory nothing.
					const asks = act !== "open" && !(held && watches);
					if (asking.current || (asks && wait.seconds > 0 && shown)) return event.preventDefault();
					asking.current = true;
					setWatching(watches);
				}}
			>
				<div className="join-body">
					<h2 ref={titleRef}>{title}</h2>
					<TextLine className="lead" guidance>
						{canInteract
							? joinLead(answers, destinationName(address, aimedAt, directoryContext, joinOwnDirectory))
							: joinLeadReadOnly}
					</TextLine>
					<div className="join-fields" inert={joining || !canInteract || undefined}>
						<Field
							id="joinAddressField"
							label={asLink ? joinLinkLabel : joinAddressLabel}
							optional={!asLink && !addressRequired ? fieldOptional : undefined}
							hint={asLink ? undefined : (
								<JoinAddressHint
									context={directoryContext}
									homeAway={homeAway && address.trim() === ""}
									onServed={(address) => {
										app.editJoin({ address });
										// The link goes with the blank address it answered.
										pressed.current?.focus();
									}}
								/>
							)}
							said={standingError?.field === "address" ? standingError.text : undefined}
						>
							{(wiring) => (
								<JoinAddress
									address={address}
									dirs={dirs}
									defaultAddress={defaultDirectoryAddress}
									directoryContext={directoryContext}
									invalid={wiring.invalid}
									describedBy={wiring.describedBy}
									onAddress={(next) => app.editJoin({ address: next })}
								/>
							)}
						</Field>
						{offersHome && (
							<MakeHomeChoice
								key={aimedAt}
								byDefault={homeDirectory == null || aimedAt === served?.id}
							/>
						)}
						<div className="join-room-step" hidden={reaching}>
							<Field
								id="room"
								label={standing == null ? joinCallIt : roomFieldLabel(standing)}
								hint={resolved.invited ? needsInvitation : undefined}
								said={standingError?.field === "room" ? standingError.text : undefined}
							>
								{(wiring) => (
									<div className="join-field-wrap" ref={roomWrap}>
										<JoinField invalid={wiring.invalid}>
											{standing == null ? undefined : (
												<JoinPrefix
													id="joinPrivate"
													fixed={resolved.fixed}
													// One answer drives both halves of this control. Keying the
													// label and the disabled state to separate conditions is how
													// they come to say different things about one question.
													label={resolved.fixed
														? joinAccessFixedLabel(standing, wantedRoom)
														: joinAccessLabel(standing, nextRoomPreset(standing))}
													onMouseDown={(event) => event.preventDefault()}
													onClick={() =>
														app.editJoin({ roomPreset: nextRoomPreset(standing) })}
												>
													{standing === "open"
														? <span className="join-hash" aria-hidden="true">#</span>
														: roomMarkGlyph(standing, 18)}
												</JoinPrefix>
											)}
											<input
												ref={field}
												id="room"
												name="room"
												placeholder={asLink ? "a room" : JOIN_DEFAULT_ROOM}
												enterKeyHint="next"
												aria-describedby={wiring.describedBy}
												aria-invalid={wiring.invalid}
												maxLength={looksLikeRoomLink(room) ? undefined : MAX_ROOM}
												value={room}
												{...suggest.aria}
												{...suggest.caret}
												onChange={(e) => {
													app.editJoin({ room: e.target.value });
													suggest.typed();
												}}
												onPaste={(e) => {
													const text = e.clipboardData.getData("text").trim();
													if (!looksLikeRoomLink(text)) return;
													e.preventDefault();
													app.editJoin({ address: text });
												}}
												onKeyDown={(e) => {
													// The list first: while a row is picked, the arrows,
													// Enter and Escape are the list's rather than the form's,
													// and Enter here would otherwise submit the card.
													suggest.keyDown(e);
												}}
												{...identifierField}
											/>
										</JoinField>
										{suggest.list !== null && (
											<MenuLayer
												holder={roomWrap}
												layer={roomOffered}
												owner="joinForm"
												className="field-offers"
											>
												{suggest.list}
											</MenuLayer>
										)}
									</div>
								)}
							</Field>
						</div>
						<Field
							id="nick"
							label={joinNickLabel}
							optional={reaching || ways !== "act" || act === "open" ? fieldOptional : undefined}
							hint={act === "open"
								? joinNickHeld
								: `${joinNickHint} ${ways === "act" ? joinNickAside : joinNickBlank}`}
							said={nickNotice == null ? undefined : (
								<>
									<span>{nickNotice}</span>
									<CopyError text={nickNotice} />
									{nickSuggestion != null && (
										<>
											{" Try "}
											<Button
												id="joinNickSuggestion"
												variant="link"
												onClick={() => app.editJoin({ nick: nickSuggestion })}
											>
												{nickSuggestion}
											</Button>
											{joinInstead}
										</>
									)}
								</>
							)}
						>
							{(wiring) => (
								<JoinField invalid={wiring.invalid}>
									<JoinPrefix label={avatarLabel}>
										<Avatar name={nick} />
									</JoinPrefix>
									<input
										id="nick"
										name="nick"
										enterKeyHint="go"
										{...identifierField}
										autoComplete="nickname"
										aria-describedby={wiring.describedBy}
										aria-invalid={wiring.invalid}
										maxLength={MAX_NICK}
										readOnly={act === "open"}
										value={nick}
										onChange={(e) => app.editJoin({ nick: e.target.value })}
									/>
								</JoinField>
							)}
						</Field>
					</div>
					{standingError?.field === "form" && standingError.text !== "" && (
						<Said id="joinError" kind="failure">{standingError.text}</Said>
					)}
					{
						/* The act, named as what pressing it does now. Busy is this card's
					    own act and nothing else: the stop beside it aborts what this press
					    started, so wearing another's work would put a stop on the card with
					    nothing behind it. */
					}
					<JoinFeedback {...wait} target={joinTarget} answered={joining || standingError != null} />
					<JoinActs
						act={act}
						ways={ways}
						running={!joining ? null : watching ? "watch" : "act"}
						nameTaken={nickAvailability.kind === "taken"}
						held={held}
						waiting={wait.seconds > 0}
						leading={pressed}
						onStop={() => halt.current?.abort()}
					/>
					<Button id="browseRoomsBtn" variant="quiet" onClick={() => app.showRail(true)}>
						{joinBrowseLiveRooms}
					</Button>
				</div>
			</form>
		</div>
	);
});

/** The button a submit came from, when one did. */
function pressedWith({ nativeEvent }: { nativeEvent: Event }): HTMLElement | null {
	return nativeEvent instanceof SubmitEvent ? nativeEvent.submitter : null;
}

function knownNickTakenText(source: "directory" | "room"): string {
	return source === "directory" ? joinNickTakenOnDirectory : joinNickTakenInRoom;
}
