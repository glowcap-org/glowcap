// The transcript's row in the table of kinds the opened view draws.
import { liveStepsLabel } from "../../../../lib/text/live_opened.ts";
import { defineKind } from "../kind.ts";
import { AskRest, titleCut } from "./AskRest.tsx";
import { transcriptLine } from "./kind.ts";
import { TranscriptWhere } from "./Within.tsx";
import { recordNotes, TranscriptBody, TranscriptDetail, TranscriptStatus } from "./TranscriptOpened.tsx";

export const transcriptOpened = defineKind(transcriptLine, {
	label: liveStepsLabel,
	Rest: AskRest,
	Settings: TranscriptWhere,
	cut: titleCut,
	Status: TranscriptStatus,
	Detail: TranscriptDetail,
	detailed: (transcript) => recordNotes(transcript) != null,
	Body: TranscriptBody,
});
