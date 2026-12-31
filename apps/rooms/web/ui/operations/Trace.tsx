// Trace publication follows the exact capability held by this workspace.
import {
	traceEndpointLabel,
	traceLead,
	traceNowTitle,
	traceOn,
	tracePublisherShared,
	tracePublisherTab,
	tracePublishing,
	traceReconnecting,
	traceRefused,
} from "../../../lib/text/trace.ts";
import { useOpenSession } from "../state/app_acts.ts";
import { Said } from "../controls/Said.tsx";
import type { TracePublishState } from "../state/operations/capabilities.ts";
import { OpsHead } from "./Head.tsx";
import { Section } from "./Section.tsx";

export function TracePane({ state }: { state: TracePublishState | null }) {
	const openSession = useOpenSession();
	if (state === null) return null;
	const publisher = openSession.kind === "attached" ? tracePublisherShared : tracePublisherTab;
	return (
		<div className="ops-pane">
			<OpsHead cap="trace">{traceLead(publisher)}</OpsHead>
			<Section title={traceNowTitle}>
				<dl className="dirfacts">
					<dt>{tracePublishing}</dt>
					<dd
						id="tracePublishing"
						data-connected={String(state.connected)}
					>
						<span
							className="tag"
							data-tone={state.connected ? undefined : state.refusal != null ? "warn" : "quiet"}
						>
							{state.connected ? traceOn : state.refusal != null ? traceRefused : traceReconnecting}
						</span>
					</dd>
					<dt>{traceEndpointLabel}</dt>
					<dd id="traceEndpoint">{state.url}</dd>
				</dl>
				{state.refusal != null && <Said id="traceRefusal" kind="failure">{state.refusal}</Said>}
			</Section>
		</div>
	);
}
