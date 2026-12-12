// A chip keeps its opened record in a dismissible dialog through loading and errors.
import { lazy, Suspense } from "react";
import { THREAD_KIND } from "../../../lib/application_data.ts";
import { liveOpenedFallback, liveOpenedPart } from "../../../lib/text/live.ts";
import { liveLoading, liveOpenedLoadFailed } from "../../../lib/text/live_parts.ts";
import { reloadNow } from "../boot.ts";
import { loadLiveOpened } from "../chunks.ts";
import { ErrorBoundary } from "../ErrorBoundary.tsx";
import { useRequestReload } from "../settings/request_reload.ts";
import type { Wanted } from "../session/managed/following.ts";
import type { LiveLineKind } from "./kind.ts";
import { LiveNote } from "./LiveNote.tsx";
import { OpenedCard } from "./OpenedCard.tsx";

class RecordModuleUnavailable extends Error {}

const session: LiveLineKind = { icon: "session", shape: "conversation", read: () => null };
const record: LiveLineKind = { icon: "steps", shape: "read", read: () => null };

const LiveOpened = lazy(() =>
	loadLiveOpened().catch((cause) => {
		throw new RecordModuleUnavailable(liveOpenedLoadFailed, { cause });
	})
);

function noRetry() {}

export function HeldView({ word, whole, open, onClose }: {
	word: string;
	whole: Wanted;
	open: boolean;
	onClose: () => void;
}) {
	const kind = word === THREAD_KIND ? session : record;
	const requestReload = useRequestReload();
	return (
		<ErrorBoundary
			part={liveOpenedPart}
			retry={(failure, reset) => failure instanceof RecordModuleUnavailable ? requestReload(reloadNow) : reset()}
			fallback={(card) => (
				<OpenedCard kind={kind} title={liveOpenedFallback} open={open} onClose={onClose} compact>
					{card}
				</OpenedCard>
			)}
		>
			<Suspense
				fallback={
					<OpenedCard kind={kind} title={liveOpenedFallback} open={open} onClose={onClose} compact>
						<LiveNote note={liveLoading} retry={false} onRetry={noRetry} />
					</OpenedCard>
				}
			>
				<LiveOpened word={word} whole={whole} open={open} onClose={onClose} />
			</Suspense>
		</ErrorBoundary>
	);
}
