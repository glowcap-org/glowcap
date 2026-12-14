// Stands in for Pi's package in tests of the Rooms extension it loads. It
// records each empty-configuration client the extension installs.
export const installed: unknown[] = [];

export function createMcpExtension(options: unknown): (pi: { calls?: string[] }) => void {
	return (pi) => {
		installed.push(options);
		pi.calls?.push("isolated client");
	};
}
