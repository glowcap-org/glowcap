// The transcript's stop control. A reader whose copy names the head's stop
// calls it, and the turn's askers, whose copies do not, post a stop act while
// the turn is under way.
import { liveStopRefused } from "../../../../lib/text/live.ts";
import { TRANSCRIPT_STOP_VERB } from "../../../../lib/generated/application_data.ts";
import type { Transcript } from "../../../../lib/live/transcript.ts";
import { askedTurn, useAct } from "../act.ts";
import { type ControlPress, useControl } from "../control.tsx";
import type { LiveCall } from "../kind.ts";
import { useLivePlace } from "../place.ts";
import { isClosed } from "./progress.ts";

export function useStop(transcript: Transcript, call: LiveCall | null, readOnly = false): ControlPress | null {
	const control = useControl(call, transcript.head.stop, TRANSCRIPT_STOP_VERB, liveStopRefused);
	const place = useLivePlace();
	const allowed = !readOnly && control == null && !isClosed(transcript.head.progress) && askedTurn(transcript, place);
	const act = useAct("stop", allowed, () => "");
	return control ?? act;
}
