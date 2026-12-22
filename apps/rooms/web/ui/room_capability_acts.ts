// The acts on a room card's capabilities, apart from the wells that draw them.
//
// Taking, recovering, and discarding a manager or moderator, minting and
// revoking the entry link, and changing the room's access all share one
// settling commitment and one busy flag, because the card refuses to close
// over a paste in flight and refuses a second act while one is answering.
// That shared state is the subject here; `RoomCapabilities.tsx` is the three
// wells that read it.

import { useState } from "react";
import { roomAccessNow } from "../../lib/text/room_authority.ts";
import { useRoomsSession } from "./controller/session.ts";
import { useRoomsBrowser } from "./controller/browser.ts";
import { useRoomsState } from "./hooks.ts";
import { actionRefusal } from "./async_action.ts";
import type { RoomConv } from "./conversation.ts";
import { useChangeGroup, useCommitSettling } from "./commitment.tsx";
import { policyForRoomPreset, type RoomPreset } from "./room_policy.ts";
import { LocalRefusal } from "../../lib/text/failure.ts";
import { roomAccessRefused } from "../../lib/text/controls.ts";
import { useSayLate } from "./late_refusal.ts";

type AuthorityAct = "drop-manager" | "drop-steward" | "revoke-steward" | "revoke-room" | "unregister-room";
/** Everything the card can start. A steward is claimed with the manager held
 * here, or taken from a pasted link. */
type Act = AuthorityAct | "take-manager" | "recover-manager" | "claim-steward" | "take-steward" | "link" | "policy";

interface AuthorityConfirmation {
	readonly act: AuthorityAct;
	readonly token: string;
}

export function useRoomCapabilityActs(
	conv: RoomConv,
	authoritySource: "local" | "foreign" | "bridge" | "unknown",
) {
	const session = useRoomsSession();
	const browser = useRoomsBrowser();
	const directoryOperatorPossessed = useRoomsState((state) =>
		state.operator !== null && state.opsDirs.operator === conv.dir
	);
	const directoryOperatorCanManage = directoryOperatorPossessed && authoritySource === "local";
	const [managerPasted, setManagerPasted] = useState("");
	const [pasted, setPasted] = useState("");
	const [confirming, setConfirming] = useState<AuthorityConfirmation | null>(null);
	/** The act under way. Each changes the same room's authority or access, so
	 * while one runs the others wait rather than race it. */
	const [running, setRunning] = useState<Act | null>(null);
	const authorityWorking = running !== null;
	const [said, setSaid] = useState<Readonly<Partial<Record<Act, string>>>>({});
	/** Put away what `acts` were last refused. */
	const forget = (...acts: Act[]) =>
		setSaid((prior) => ({ ...prior, ...Object.fromEntries(acts.map((act) => [act, ""])) }));
	/** Open one question, or none. The last one's refusal goes with it. */
	const ask = (next: AuthorityConfirmation | null) => {
		forget("drop-manager", "drop-steward", "revoke-steward", "revoke-room", "unregister-room");
		setConfirming(next);
	};
	const commit = useCommitSettling();
	const sayLate = useSayLate();
	/** Start `act`. A refusal keeps the card open to say it, and a card already
	 * gone leaves it to a notice. */
	const run = (act: Act, work: () => Promise<string>, landed = () => {}) => {
		if (authorityWorking) return;
		commit.begin();
		setRunning(act);
		forget(act);
		void actionRefusal(work).then((refused) => {
			setSaid((prior) => ({ ...prior, [act]: refused }));
			if (refused === "") return landed();
			commit.finish(true);
			sayLate(refused, (why) => roomAccessRefused(conv.id, why));
		}).finally(() => {
			setRunning(null);
			commit.finish();
		});
	};
	const held = conv.grants.has("steward");
	const managerHeld = conv.managerToken !== undefined;
	const canRevoke = managerHeld || directoryOperatorCanManage;
	const changePolicy = (next: RoomPreset) =>
		run(
			"policy",
			() => session.setManagedRoomPolicy(conv.key, policyForRoomPreset(next)),
			() => browser.toast("success", roomAccessNow(next)),
		);
	// Whether each paste field is on screen. One authority for it, because the
	// same answer decides two things that must agree: whether the field renders,
	// and whether what it holds counts as an unsaved change. Read apart, a route
	// that takes the capability some other way (minting one, recovering one)
	// leaves text behind a field that is gone, and the card then refuses
	// to close over changes a reader cannot see, find, or edit.
	const managerTakeShown = conv.managerToken == null && authoritySource !== "bridge";
	const stewardTakeShown = !held;
	useChangeGroup(`room-capabilities:${conv.key}`, {
		dirty: (managerTakeShown && managerPasted !== "") || (stewardTakeShown && pasted !== ""),
		discard: () => {
			if (authorityWorking) {
				throw new LocalRefusal("room-link-busy");
			}
			setManagerPasted("");
			setPasted("");
			forget("take-manager", "claim-steward", "take-steward");
		},
		settling: commit.current,
	});
	const claimSteward = () => {
		forget("take-steward");
		run("claim-steward", () => session.stewardRoom(conv.key));
	};
	const takeSteward = () => {
		forget("claim-steward");
		run("take-steward", () => session.stewardRoom(conv.key, pasted), () => setPasted(""));
	};
	const takeManager = () => {
		forget("recover-manager");
		run("take-manager", () => session.managerRoom(conv.key, managerPasted), () => setManagerPasted(""));
	};
	const recoverManager = () => {
		forget("take-manager");
		run("recover-manager", () => session.recoverRoomManager(conv.key));
	};
	const createLink = () => run("link", () => session.createRoomLink(conv.key));
	const changeAuthority = ({ act }: AuthorityConfirmation, work: () => Promise<string>, success: string) =>
		run(act, work, () => {
			setConfirming(null);
			browser.toast("success", success);
		});
	const roomToken = conv.linkToken ?? null;
	const managerToken = conv.managerToken ?? null;
	const stewardToken = conv.stewardToken ?? null;
	const revokeAuthority = (kind: "room" | "steward", token: string) =>
		conv.managerToken != null
			? session.revokeManagedRoomAuthority(conv.key, kind, token)
			: session.revokeRoomAuthority(kind, token);
	return {
		running,
		said,
		forget,
		claimSteward,
		takeSteward,
		directoryOperatorPossessed,
		directoryOperatorCanManage,
		managerPasted,
		setManagerPasted,
		pasted,
		setPasted,
		confirming,
		ask,
		authorityWorking,
		held,
		managerHeld,
		canRevoke,
		changePolicy,
		managerTakeShown,
		stewardTakeShown,
		takeManager,
		recoverManager,
		createLink,
		changeAuthority,
		roomToken,
		managerToken,
		stewardToken,
		revokeAuthority,
	};
}
