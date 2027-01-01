/** `text` with its URL escapes undone, for reading and never for dialing. A
 * malformed escape stays as it is, so a badly written address still has a name. */
export function unescaped(text: string): string {
	try {
		return decodeURIComponent(text);
	} catch {
		return text;
	}
}
