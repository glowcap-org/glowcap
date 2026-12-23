// One Rooms member's own identity on a bridged service, drawn from the
// bridge's declared form.
//
// The bridge says what it needs and Rooms decides what that looks like, so
// nothing here knows any service's fields or states. The form is asked for
// when the surface opens and again when the seat moves, because a form is
// declared for the state its bridge is in now. BridgeFormView owns the
// drawing, the secret custody, and the declared second steps. This owns only
// fetching the declaration and routing a submission to the session.

import { useEffect, useRef, useState } from "react";
import { useRoomsSession } from "../controller/session.ts";
import { Button } from "../Button.tsx";
import { Said } from "../Said.tsx";
import { BridgeFormView } from "./BridgeFormView.tsx";
import type { BridgeForm } from "../../../lib/bridge/form.ts";
import type { RoomConv } from "../conversation.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import { partTryAgain } from "../../../lib/text/page.ts";

export function BridgeIdentityForm(
	{ conv, connected, stateKey }: { conv: RoomConv; connected: boolean; stateKey: string },
) {
	const session = useRoomsSession();
	const [loaded, setLoaded] = useState<
		{
			session: typeof session;
			key: string;
			form: BridgeForm | null;
		} | null
	>(null);
	const form = loaded?.session === session && loaded.key === conv.key ? loaded.form : null;
	const [fetchWhy, setFetchWhy] = useState("");
	const [attempt, setAttempt] = useState(0);
	const [reading, setReading] = useState(false);
	// A seat change asks for the form again and keeps the one on screen until the
	// answer, so what is half-typed in it stays.
	// A superseded promise no longer owns this form: a seat change refetching
	// the declaration must not install a stale one over the newer state.
	const fetchRequest = useRef(0);

	useEffect(() => {
		const own = ++fetchRequest.current;
		setReading(true);
		void Promise.resolve().then(() => session.bridgeForm(conv.key)).then((declared) => {
			if (fetchRequest.current !== own) return;
			setFetchWhy("");
			setLoaded({ session, key: conv.key, form: declared });
		}).catch((error) => {
			if (fetchRequest.current === own) setFetchWhy(refusalText(error));
		}).finally(() => {
			if (fetchRequest.current === own) setReading(false);
		});
		return () => {
			fetchRequest.current += 1;
		};
	}, [session, conv.key, stateKey, attempt]);

	// Under a form already read, what it says may have changed since.
	const unread = fetchWhy !== "" && (
		<>
			<Said id="convcardBridgeUnread" kind="failure">{fetchWhy}</Said>
			<div className="actions">
				<Button variant="quiet" busy={reading} onClick={() => setAttempt((value) => value + 1)}>
					{partTryAgain}
				</Button>
			</div>
		</>
	);
	if (form == null) return unread && <div className="group well">{unread}</div>;
	return (
		<div className="group well" role="group" aria-label={form.title}>
			<p className="group-label">{form.title}</p>
			<p className="hint" id="convcardBridgeState">{form.said}</p>
			<BridgeFormView
				form={form}
				seat={conv.seat?.key}
				idPrefix="convcardBridge"
				group="bridge-identity"
				connected={connected}
				standingIssue={conv.bridgeIssue}
				onAct={(action, answers, secrets) =>
					session.submitBridgeForm(conv.key, form.scope, action, answers, secrets)}
			/>
			{unread}
		</div>
	);
}
