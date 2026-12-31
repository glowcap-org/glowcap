/** How `zig build rooms-dev` stops the processes it started: a polite
 * SIGTERM, then SIGKILL once the child's grace runs out. */

async function signal(
	child: Deno.ChildProcess,
	status: Promise<Deno.CommandStatus>,
	value: Deno.Signal,
): Promise<void> {
	try {
		child.kill(value);
	} catch (error) {
		if (error instanceof Deno.errors.NotFound) return;
		let timer: ReturnType<typeof setTimeout> | undefined;
		const ended = await Promise.race([
			status.then(() => true),
			new Promise<false>((resolve) => {
				timer = setTimeout(() => resolve(false), 0);
			}),
		]);
		if (timer != null) clearTimeout(timer);
		if (!ended) throw error;
	}
}

/** Stop `child` and wait for it, killing it once `graceMs` passes. Preserve
 * an application failure even if the child reported it while stopping. */
export async function retire(
	child: Deno.ChildProcess,
	status: Promise<Deno.CommandStatus>,
	name: string,
	graceMs: number,
): Promise<void> {
	await signal(child, status, "SIGTERM");
	let timer: ReturnType<typeof setTimeout> | undefined;
	const ended = await Promise.race([
		status,
		new Promise<null>((resolve) => {
			timer = setTimeout(() => resolve(null), graceMs);
		}),
	]);
	if (timer != null) clearTimeout(timer);
	if (ended != null) {
		// A child can let SIGTERM end its process rather than handling it.
		if (ended.success || ended.signal === "SIGTERM") return;
		throw new Error(`${name} exited during shutdown (${ended.signal ?? ended.code})`);
	}
	await signal(child, status, "SIGKILL");
	const forced = await status;
	throw new Error(`${name} ignored SIGTERM and was killed (${forced.code})`);
}
