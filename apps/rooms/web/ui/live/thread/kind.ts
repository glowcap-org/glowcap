// The thread's row in the table of kinds the opened view draws. A thread is
// an agent's session, which is a thread of its conversation. It stands
// beneath a turn's transcript that links it, where the turn's dialog draws it
// as a chip at the right end of its status line, and the chip opens the
// session's own view: its
// name, its harness and settings, the conversation's lines in the thread
// with the conversation's composer under them (`ThreadView.tsx`), and how it
// stands. A chip beside the conversation's send reaches the same view
// (`SessionChips.tsx`). No line links a thread on its own, so a line draws no
// thread and the whole kind loads with the opened view.
import { parseThread } from "../../../../lib/live/thread.ts";
import { liveThreadStatusWords } from "../../../../lib/text/live.ts";
import { liveThreadLabel } from "../../../../lib/text/live_opened.ts";
import { defineKind } from "../kind.ts";
import { ThreadSettings } from "./Settings.tsx";
import { THREAD_PROGRESS, ThreadChip, ThreadTitle } from "./ThreadParts.tsx";
import { ThreadCompose, ThreadFoot, ThreadLines } from "./ThreadView.tsx";

export const threadKind = defineKind(
	{
		parse: parseThread,
		title: (thread) => thread.harness,
		icon: "session",
		shape: "conversation",
		stands: (thread) => liveThreadStatusWords[thread.status],
		progress: (thread) => THREAD_PROGRESS[thread.status],
		Line: ThreadChip,
		// A thread gives a line no words of its own.
		words: () => null,
	},
	{
		label: liveThreadLabel,
		Title: ThreadTitle,
		Settings: ThreadSettings,
		Status: ThreadFoot,
		Body: ThreadLines,
		Compose: ThreadCompose,
	},
);
