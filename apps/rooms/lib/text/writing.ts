// The keys and pointers a reader sees where they write. The Writing tab of Help
// has the rest, in `writing_help.ts`.

/** The line under an empty, focused field: the keys a first keystroke needs,
 * and one way to the rest. */
interface ComposerHintItem {
	readonly key: string;
	readonly does: string;
}

const composerHintMessage: readonly ComposerHintItem[] = [
	{ key: "Enter", does: "to send" },
	{ key: "Shift+Enter", does: "for a new line" },
	{ key: "mod+B", does: "bold" },
	{ key: "mod+I", does: "italic" },
	{ key: "/", does: "for a command" },
];
const composerHintDirectory: readonly ComposerHintItem[] = [
	{ key: "Enter", does: "to run" },
	{ key: "/", does: "for a command, like /help" },
];
/** The hint for a directory conversation's field or a message field, with the
 * slash only when `commands` says a slash in the field lists some. */
export function composerHint(directory: boolean, commands: boolean): readonly ComposerHintItem[] {
	const items = directory ? composerHintDirectory : composerHintMessage;
	return commands ? items : items.filter((item) => item.key !== "/");
}
/** The way from the hint to the writing help. */
export const composerHintFormatting = "Formatting";

/** What `/help` adds after the command list. It uses plain words, since the
 * line renders as a message and bold markers would show as bold. */
export const helpCommandFormatting = "Messages take Markdown. The Writing tab of Help shows what you can write.";
