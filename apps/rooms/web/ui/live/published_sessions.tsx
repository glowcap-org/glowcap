// The agent sessions a conversation has published, read once for the chips by
// its composer. A turn in the log opens its session from the same rows.
import { createContext, type ReactNode, useContext, useLayoutEffect, useState } from "react";

export interface StandingSession {
	word: string | null;
	author: string;
	nick: string;
	kind: string;
	link: string;
}

export interface PublishedSessions {
	readonly conversation: string;
	readonly rows: readonly StandingSession[];
}

const Published = createContext<PublishedSessions | null>(null);
const Publish = createContext<((value: PublishedSessions | null) => void) | null>(null);

export function PublishedSessionsProvider({ children }: { children: ReactNode }) {
	const [published, publish] = useState<PublishedSessions | null>(null);
	return (
		<Publish.Provider value={publish}>
			<Published.Provider value={published}>{children}</Published.Provider>
		</Publish.Provider>
	);
}

export function usePublishedSessions(): PublishedSessions | null {
	return useContext(Published);
}

/** Publishes `rows` for as long as the caller is drawn. */
export function usePublishSessions(conversation: string, rows: readonly StandingSession[] | undefined): void {
	const publish = useContext(Publish);
	useLayoutEffect(() => {
		if (rows == null || publish == null) return;
		publish({ conversation, rows });
		return () => publish(null);
	}, [conversation, publish, rows]);
}
