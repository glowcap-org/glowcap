// Scroll memory remains bounded to the most recently visited workspace positions.
import { SESSION_CONTENT } from "../../../lib/generated/session_content_data.ts";
import { ScrollMemory } from "../../../web/ui/behavior/scroll_memory.ts";
import { assert } from "../../support/assert.ts";
import { initializeApplication } from "../../support/application.ts";

// The ceiling is the Rust workspace's, which the page asks the application for.
await initializeApplication();

const MAX_WORKSPACE_CONVERSATIONS = SESSION_CONTENT.limits.conversations;

/** A place on no line, `top` from the start. */
const leftAt = (top: number) => ({ line: null, past: 0, top });

Deno.test("scroll memory keeps only the most recently visited workspace", () => {
	const memory = new ScrollMemory();
	for (let at = 0; at < MAX_WORKSPACE_CONVERSATIONS; at += 1) {
		memory.remember(`conversation-${at}`, leftAt(at));
	}
	memory.remember("conversation-0", leftAt(700));
	memory.remember("one-more", leftAt(800));
	assert(memory.size === MAX_WORKSPACE_CONVERSATIONS, "scroll memory grew past the workspace ceiling");
	assert(memory.recall("conversation-0")?.top === 700, "an active conversation lost its latest place");
	assert(memory.recall("conversation-1") === undefined, "scroll memory retained its least-recently used row");
	assert(memory.recall("one-more")?.top === 800, "scroll memory lost the newly admitted row");
	memory.remember("one-more", undefined);
	assert(memory.recall("one-more") == null, "a conversation left at its end came back to an older place");
});
