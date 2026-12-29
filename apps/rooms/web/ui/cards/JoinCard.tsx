// The card the page opens with, and the one it comes back to when you leave a
// room without entering another.
//
// React owns the form's wait. The opening owns acquisition and retains dispatched
// work after cancellation, so stopping releases the fields immediately without
// discarding a receipt or selecting a late answer.

import { useActionCooldown } from "../ActionFeedback.tsx";
import { activeRefusal, admissionRefusal, joinRefusalKeys, remaining } from "../admission_feedback.ts";
import { useSayJoinLate } from "./join_late.ts";
import { memo, useActionState, useContext, useEffect, useRef } from "react";
import { SurfaceShown } from "../async_action.ts";
import { avatarLabel, fieldOptional } from "../../../lib/text/controls.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import { MAX_NICK, MAX_ROOM, nickRefusal } from "../limits.ts";
import { tooLong } from "../text.ts";
import { MAKE_HOME_FIELD, MakeHomeChoice } from "./MakeHomeChoice.tsx";
import { identifierField } from "../field.ts";
import { useRoomsBrowser } from "../controller/browser.ts";
import { type JoinNicknameIntent, useRoomsSession } from "../controller/session.ts";
import { useRoomsProjection, useRoomsState } from "../hooks.ts";
import { useCardHeight } from "../card_height.ts";
import { useSuggest } from "../Suggest.tsx";
import { Avatar } from "../Avatar.tsx";
import { Button } from "../Button.tsx";
import { TextLine } from "../TextLine.tsx";
import { useTextArrival } from "../text_arrival.ts";
import { useAtRest, useWhileRunning } from "../presentation.ts";
import { nextRoomPreset } from "../room_policy.ts";
import {
	destinationName,
	type DirectoryDestinationContext,
	JOIN_DEFAULT_ROOM,
	type JoinAnswers,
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
	suggestedJoinNick,
	typedRoomLink,
} from "../joining.ts";
import { answerJoinNick, joinNickAvailability, ownJoinNick } from "../join_nick.ts";
import { NICK_TAKEN, NO_SERVER } from "../../../lib/error_codes.ts";
import { JoinField, JoinPrefix } from "./JoinField.tsx";
import { JoinAddress, JoinAddressHint } from "./JoinAddress.tsx";
import { JoinFeedback } from "./JoinFeedback.tsx";
import { Field } from "../Field.tsx";
import { MenuLayer } from "../Menu.tsx";
import { roomMarkGlyph } from "../room_mark.tsx";
import {
	joinAccessFixedLabel,
	joinAccessLabel,
	joinAddressLabel,
	joinBrowseLiveRooms,
	joinCallIt,
	joinChooseAnotherName,
	joinConnect,
	joinConnecting,
	joinCreateRoom,
	joinCreating,
	joinInstead,
	joinJoining,
	joinJoinRoom,
	joinLeadReadOnly,
	joinLinkLabel,
	joinNeedsAddress,
	joinNeedsAddressServerQuiet,
	joinNickAside,
	joinNickHint,
	joinNickLabel,
	joinNickTakenInRoom,
	joinNickTakenOnDirectory,
	joinNotAnAddress,
	joinNotARoomLink,
	joinOwnDirectory,
	joinReadOnlySession,
	joinStopConnecting,
	joinStopCreating,
	joinStopJoining,
	joinTitleCreate,
	joinTitleJoin,
	roomFieldLabel,
} from "../../../lib/text/join.ts";
import { Said } from "../Said.tsx";
import type { DirId, DirView } from "../directory.ts";
import { WorkingAction } from "../WorkingAction.tsx";
import { suggestedNickname } from "../application.ts";
import { useUnsavedForm } from "../commitment.tsx";
import { JOIN_FORM } from "../settings/change_groups.ts";
import { type JoinError, movedOn, stillAsked, type Waits } from "./join_refusal.ts";
import { answers as heldAnswers, joinAnswersStanding, SPENT_JOIN } from "../store/reaching.ts";

function nickTargetKey(target: ReturnType<typeof joinNickTarget>): string | null {
	return target === null ? null : JSON.stringify([target.directory, target.link, target.room.toLowerCase()]);
}

export const JoinCard = memo(function JoinCard(
	{ answers, resolved, dirs, directoryContext, canInteract }: {
		canInteract: boolean;
		/** Every field, with the evidence behind it. Resolved from the act that
		 * put this card up rather than held as state, so the same card is a gate
		 * on a link and a blank form from the rail without either one having to
		 * clear up after the other. The lock rides along for the same reason the
		 * others do: the rail's room panel names this room too, and its lock has
		 * to be this lock. */
		answers: JoinAnswers;
		/** The same render-time answer used by the linked rail field. */
		resolved: JoinResolution;
		/** Every directory this tab already holds. Offered from the address field's
		 * own mark, so an address that is already known does not have to be typed
		 * or pasted again. */
		dirs: ReadonlyMap<DirId, DirView>;
		directoryContext: DirectoryDestinationContext;
	},
) {
	const browser = useRoomsBrowser();
	const session = useRoomsSession();
	const server = useRoomsState((state) => state.server);
	const homeDirectory = directoryContext.home;
	const room = answers.room.value;
	const address = answers.address.value;
	const nick = answers.nick.value;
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
	const homeAway = homeDirectory != null && dirs.get(homeDirectory)?.session === "disconnected";
	const served = directoryContext.served;
	const asLink = typedRoomLink(address, room) !== null;
	// What the world says about what has been asked for. Resolved on every
	// render and never written back: the reader's own standing outlives a
	// directory that happens to hold the name, and comes back the moment they
	// point somewhere else. The rail's own control reads this same answer, so
	// the two cannot disagree about one question.
	const { standing } = resolved;
	const wantedRoom = room.trim();
	const projection = useRoomsProjection();
	// Read from the destination a submit would ask for, so a wait filed under it
	// is found again.
	const refusalTarget = (address: string, room: string, { fixed }: JoinResolution) => {
		const asked = submittedRoomDestination(address, room, answers.room.from, fixed, roomPreset);
		const target = joinRefusalTarget(asked, directoryContext, session.directoryId);
		return { ...target, name: joinName(asked) };
	};
	const joinTarget = refusalTarget(address, room, resolved);
	const cooldown = useActionCooldown(joinRefusalKeys(joinTarget.directory, joinTarget.room));
	const answerNick = (
		requested: string,
		at: string,
		target: ReturnType<typeof joinNickTarget>,
		refusal: JoinError = null,
	) => {
		const offered = suggestedJoinNick(at, dirs, directoryContext, session.directoryId);
		const refusedSuggestion = refusal?.field === "nick" && refusal.suggestion !== undefined &&
				refusal.implicitFor === offered && refusal.forTarget === nickTargetKey(target)
			? refusal.suggestion
			: null;
		return answerJoinNick(
			requested,
			offered,
			target,
			target === null ? null : ownJoinNick(dirs.get(target.directory)),
			target === null
				? null
				: [...(dirs.get(target.directory)?.dmablePeers.values() ?? [])].map((peer) => peer.name),
			conversations,
			members,
			refusedSuggestion === null ? null : { suggestion: refusedSuggestion },
		);
	};
	const halt = useRef<AbortController | null>(null);
	const asking = useRef(false);
	const shown = useContext(SurfaceShown);
	useEffect(() => () => halt.current?.abort(), []);
	const submit = async (was: JoinError, form: FormData): Promise<JoinError | Waits> => {
		const run = new AbortController();
		halt.current = run;
		let failureField: "address" | "form" = "form";
		try {
			const typed = (field: string) => String(form.get(field) ?? "");
			const typedText = typed("joinAddressField");
			const typedNick = typed("nick");
			const typedRoom = typed("room");
			const reach = { home: form.get(MAKE_HOME_FIELD) === "on", signal: run.signal };
			const goesBy = (base: string): JoinNicknameIntent =>
				typedNick === "" ? { kind: "automatic", base } : { kind: "exact", name: typedNick };
			if (addressRequired && typedText.trim() === "") {
				// A blank address names the home directory, and this page has none to
				// mean: with no Rooms server there is none to come, and with one the
				// server has not answered. Either way the field is what the reader
				// fills, so the refusal stands on it rather than asking for a server.
				return {
					field: "address",
					text: server == null ? joinNeedsAddress : joinNeedsAddressServerQuiet(new URL(server.base).host),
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
			if (linked === null && typedText.trim() !== "" && session.directoryId(typedText.trim()) == null) {
				return { field: "address", text: joinNotAnAddress };
			}
			let nick = answerNick(typedNick, typedText, null, was).request;
			if (nick.length > MAX_NICK) {
				return { field: "nick", text: tooLong("name", MAX_NICK, "characters"), forNick: nick };
			}
			const nickWhy = nickRefusal(nick);
			if (nickWhy != null) return { field: "nick", text: nickWhy, forNick: nick };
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
				dirs,
				directoryContext,
				session.directoryId,
			);
			failureField = submitted.act === "connect" ? "address" : "form";
			if (submitted.act === "connect") {
				const { directory, room } = refusalTarget(typedText, typedRoom, submitted);
				const waits = joinRefusalKeys(directory, room);
				const waited = activeRefusal(projection.get().actionRefusals, waits);
				const why = await session.reachDirectory(
					typedText,
					goesBy(nick),
					reach,
				);
				if (run.signal.aborted) return null;
				// A wait is said over the button with its countdown, once. A refusal
				// that names no time is said on the address.
				const waiting = activeRefusal(projection.get().actionRefusals, waits);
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
				session.directoryId,
			);
			const targetKey = nickTargetKey(target);
			const implicitFor = typedNick === ""
				? suggestedJoinNick(typedText, dirs, directoryContext, session.directoryId)
				: undefined;
			const nickAnswer = answerNick(typedNick, typedText, target, was);
			nick = nickAnswer.request;
			const availability = nickAnswer.availability;
			if (availability.kind === "taken") {
				return {
					field: "nick",
					text: knownNickTakenText(availability.source),
					forNick: nick,
					forTarget: targetKey,
					implicitFor,
					suggestion: availability.suggestion,
				};
			}
			const standing = joinAnswersStanding(projection);
			const outcome = await session.join(
				roomDestination,
				goesBy(nick),
				reach,
			);
			// The room it opens takes this card away, which gives the run up after
			// it landed. Its answers are spent all the same, unless the reader is
			// already typing others.
			if (outcome.ok && (!run.signal.aborted || standing())) {
				browser.editJoin(SPENT_JOIN);
			}
			if (run.signal.aborted) return null;
			if (!outcome.ok) {
				if (outcome.code === NICK_TAKEN) {
					const after = joinNickAvailability(nick, target, null, null, conversations, members);
					return {
						field: "nick",
						text: outcome.text,
						forNick: nick,
						forTarget: targetKey,
						implicitFor,
						suggestion: after.kind === "taken" ? after.suggestion : suggestedNickname(nick),
					};
				}
				// A refusal the directory filed is said over the button, and a page
				// with no server asks for one.
				if (admissionRefusal(outcome.failure) != null) return { keeps: null };
				if (outcome.text === "" || outcome.code === NO_SERVER) return null;
				return { field: "form", text: outcome.text };
			}
			return null;
		} catch (err) {
			if (run.signal.aborted) return null;
			const text = refusalText(err);
			return { field: failureField, text };
		} finally {
			if (halt.current === run) halt.current = null;
		}
	};
	const sayLate = useSayJoinLate();
	const [error, join, joining] = useActionState(async (was: JoinError, form: FormData): Promise<JoinError> => {
		const answer = await submit(was, form).finally(() => asking.current = false);
		if (answer === null) return null;
		const asked = { address, room, nick };
		const held = heldAnswers(projection);
		const now = { address: held.address.value, room: held.room.value, nick: held.nick.value };
		if ("keeps" in answer) {
			sayLate(null, joinTarget, movedOn({ field: "form", text: "" }, asked, now));
			return answer.keeps;
		}
		sayLate(answer.text, joinTarget, movedOn(answer, asked, now));
		return { ...answer, asked };
	}, null);
	// The card asks one question at a time. A directory the reader named and this
	// tab has not reached has no listing, so there is nothing here that could
	// tell one room from another, name a standing, or say whether a name makes a
	// room or enters one. So the card asks for the directory first and the room
	// after, and its one act reaches rather than joins until it has.
	//
	// One control either way. A second button beside the submit would be two
	// controls for one question, and a reader would have to work out which of
	// them their typing was for.
	//
	// The room a press makes is listed before the press is answered, so the card
	// goes on naming the act it is doing.
	const act = useWhileRunning(resolved.act, joining);
	const reaching = act === "connect";
	const making = act === "create";
	const rested = useAtRest(making, room);
	const title = (joining ? making : rested) ? joinTitleCreate : joinTitleJoin;
	const titleRef = useTextArrival<HTMLHeadingElement>(title);
	const standingError = error !== null && stillAsked(error, { address, room, nick }, reaching) ? error : null;
	const field = useRef<HTMLInputElement>(null);
	const pressed = useRef<HTMLButtonElement>(null);
	const aimedAt = session.directoryId(address.trim());
	const nickTarget = joinNickTarget(address, room, directoryContext, session.directoryId);
	// Offered while the join or connect about to run is what brings in the
	// directory, and kept until that settles.
	const offersHome = useWhileRunning(
		!asLink && address.trim() !== "" && aimedAt !== homeDirectory && (homeDirectory == null || homeAway) &&
			(aimedAt == null || dirs.get(aimedAt)?.session !== "connected"),
		joining,
	);
	const nickAnswer = answerNick(nick, address, nickTarget, error);
	const who = nickAnswer.request;
	const nickAvailability = nickAnswer.availability;
	const refusedNick = error?.field === "nick" &&
			(error.forNick === undefined ||
				(error.forNick === who &&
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
	const roomOffers = joinRoomOffers(address, room, dirs, directoryContext, session.directoryId);
	// The box the list of room names is measured from, and the layer it is drawn
	// in. Its own, not the address menu's: the two can be open at once.
	const roomWrap = useRef<HTMLDivElement>(null);
	const roomOffered = useRef<HTMLDivElement>(null);
	const suggest = useSuggest({
		id: "room",
		label: asLink ? joinCallIt : roomFieldLabel(standing),
		offers: roomOffers,
		value: room,
		sigil: "#",
		onTake: (name) => {
			browser.editJoin({ room: name });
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
				onSubmit={(event) =>
					asking.current || (cooldown > 0 && shown) ? event.preventDefault() : (asking.current = true)}
			>
				<div className="join-body">
					<h2 ref={titleRef}>{title}</h2>
					<TextLine className="lead" guidance={canInteract}>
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
										browser.editJoin({ address });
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
									onAddress={(next) => browser.editJoin({ address: next })}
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
								label={asLink ? joinCallIt : roomFieldLabel(standing)}
								said={standingError?.field === "room" ? standingError.text : undefined}
							>
								{(wiring) => (
									<div className="join-field-wrap" ref={roomWrap}>
										<JoinField invalid={wiring.invalid}>
											{asLink ? undefined : (
												<JoinPrefix
													id="joinPrivate"
													disabled={resolved.fixed}
													// One answer drives both halves of this control. Keying the
													// label and the disabled state to separate conditions is how
													// they come to say different things about one question.
													label={resolved.fixed
														? joinAccessFixedLabel(standing, wantedRoom)
														: joinAccessLabel(standing, nextRoomPreset(standing))}
													onMouseDown={(event) => event.preventDefault()}
													onClick={() =>
														browser.editJoin({ roomPreset: nextRoomPreset(standing) })}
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
													browser.editJoin({ room: e.target.value });
													suggest.typed();
												}}
												onPaste={(e) => {
													const text = e.clipboardData.getData("text").trim();
													if (!looksLikeRoomLink(text)) return;
													e.preventDefault();
													browser.editJoin({ address: text });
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
							hint={`${joinNickHint} ${joinNickAside}`}
							said={nickNotice == null ? undefined : (
								<>
									<span>{nickNotice}</span>
									{nickSuggestion != null && (
										<>
											{" Try "}
											<Button
												id="joinNickSuggestion"
												variant="link"
												onClick={() => browser.editJoin({ nick: nickSuggestion })}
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
										<Avatar name={who} />
									</JoinPrefix>
									<input
										id="nick"
										name="nick"
										placeholder={nickAnswer.placeholder}
										enterKeyHint="go"
										{...identifierField}
										autoComplete="nickname"
										aria-describedby={wiring.describedBy}
										aria-invalid={wiring.invalid}
										maxLength={MAX_NICK}
										value={nick}
										onChange={(e) => browser.editJoin({ nick: e.target.value })}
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
					<JoinFeedback target={joinTarget} answered={joining || standingError != null} />
					<WorkingAction
						type="submit"
						id="joinBtn"
						ref={pressed}
						size="large"
						block
						busy={joining}
						busyLabel={reaching ? joinConnecting : making ? joinCreating : joinJoining}
						disabled={!canInteract || nickAvailability.kind === "taken"}
						aria-disabled={cooldown > 0 || undefined}
						stopId="joinStop"
						stopLabel={reaching ? joinStopConnecting : making ? joinStopCreating : joinStopJoining}
						onStop={() => halt.current?.abort()}
					>
						{!canInteract
							? joinReadOnlySession
							: nickAvailability.kind === "taken"
							? joinChooseAnotherName
							: reaching
							? joinConnect
							: making
							? joinCreateRoom
							: joinJoinRoom}
					</WorkingAction>
					<Button id="browseRoomsBtn" variant="quiet" onClick={() => browser.showRail(true)}>
						{joinBrowseLiveRooms}
					</Button>
				</div>
			</form>
		</div>
	);
});

function knownNickTakenText(source: "directory" | "room"): string {
	return source === "directory" ? joinNickTakenOnDirectory : joinNickTakenInRoom;
}
