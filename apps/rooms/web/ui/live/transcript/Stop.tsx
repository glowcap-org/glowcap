// The transcript's stop control. A reader whose copy names the head's stop
// calls it, and the turn's askers, whose copies do not, post a stop act while
// the turn is under way.
import { TRANSCRIPT_STOP_VERB } from "../../../../lib/application_data.ts";
import type { Transcript } from "../../../../lib/live/transcript.ts";
import { liveStopRefused } from "../../../../lib/text/controls.ts";
import { useAct, useAsked } from "../act.ts";
import { type ControlPress, useControl } from "../control.tsx";
import type { LiveCall } from "../kind.ts";
import { isClosed } from "./progress.ts";

export function useStop(transcript: Transcript, call: LiveCall | null, readOnly = false): ControlPress | null {
	const control = useControl(call, transcript.head.stop, TRANSCRIPT_STOP_VERB, liveStopRefused);
	const asked = useAsked(transcript, !readOnly && control == null && !isClosed(transcript.head.progress));
	const act = useAct("stop", asked, () => "");
	return control ?? act;
}
