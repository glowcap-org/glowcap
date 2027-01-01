// A command inside a line, as the one status unit every view draws
// (`LiveWork.tsx`): its mark, the command as it was typed, how it stands,
// and the act that stops it for a reader whose copy holds its stop.
// It is one line whatever the command prints, so a line that holds one
// never changes height under its reader.
import { terminalStopRefused } from "../../../../lib/text/live.ts";
import { TERMINAL_STOP_VERB } from "../../../../lib/generated/application_data.ts";
import { ClampLabel } from "../../controls/Clamp.tsx";
import { ControlRefused, useControl } from "../control.tsx";
import type { LiveDrawn } from "../kind.ts";
import { LiveWork } from "../LiveWork.tsx";
import type { TerminalDrawing } from "./drawing.ts";
import { terminalProgress, terminalStatusText } from "./status.ts";

export function TerminalLine({ value, call }: LiveDrawn<TerminalDrawing>) {
	const stop = useControl(call, value.control, TERMINAL_STOP_VERB, terminalStopRefused);
	const word = terminalProgress(value.status);
	return (
		<div className="live-body" data-progress={word}>
			<div className="live-head">
				<LiveWork progress={word} said={terminalStatusText(value.status)} stop={stop} title={value.title}>
					<ClampLabel className="live-command">{value.title}</ClampLabel>
				</LiveWork>
			</div>
			<ControlRefused press={stop} />
		</div>
	);
}
