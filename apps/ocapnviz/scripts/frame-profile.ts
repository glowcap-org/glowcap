import type { CDPSession, Page } from "playwright";
import type { Engine } from "../src/engine/engine.ts";

declare global {
	var __ocv: { engine?: Engine } | undefined;
}

/** Keep the sampler in the page. Only the completed measurements cross back. */
export async function measureFrames(page: Page, cdp: CDPSession, seconds: number, loop: boolean) {
	const sampler = await page.evaluateHandle((loop) => {
		const engine = globalThis.__ocv?.engine;
		if (!engine) throw new Error("No visualization engine on this page");
		const samples: { dt: number; t: number }[] = [];
		let loops = 0;
		let last = performance.now();
		const tick = () => {
			const now = performance.now();
			const t = engine.clock.t;
			samples.push({ dt: now - last, t });
			last = now;
			if (loop && (engine.clock.isAtEnd || t >= engine.doc.duration)) {
				engine.restart();
				engine.clock.play();
				loops++;
			}
			frame = requestAnimationFrame(tick);
		};
		let frame = requestAnimationFrame(tick);
		return () => {
			cancelAnimationFrame(frame);
			return { samples, loops };
		};
	}, loop);
	try {
		await cdp.send("Profiler.start");
		await page.waitForTimeout(seconds * 1000);
		const { profile } = await cdp.send("Profiler.stop");
		const frames = await sampler.evaluate((finish) => finish());
		const { nodes, samples, startTime, endTime } = profile;
		if (!samples?.length || !frames.samples.length) throw new Error("Empty frame or CPU profile");
		const windowMs = (endTime - startTime) / 1000;

		// The profiler returns a call tree. Accumulate each child's samples into
		// its parent once, even when callers rank the same profile several ways.
		const ticks = new Map<number, number>();
		for (const id of samples) ticks.set(id, (ticks.get(id) ?? 0) + 1);
		const children = new Map(nodes.map((node) => [node.id, node.children ?? []]));
		const root = nodes[0];
		if (!root) throw new Error("Empty call tree");
		const order = [root.id];
		for (const id of order) {
			for (const child of children.get(id) ?? []) {
				if (order.length >= nodes.length) throw new Error("Invalid profiler call tree");
				order.push(child);
			}
		}
		for (const id of order.reverse()) {
			let total = ticks.get(id) ?? 0;
			for (const child of children.get(id) ?? []) total += ticks.get(child) ?? 0;
			ticks.set(id, total);
		}
		const msPerTick = windowMs / samples.length;
		const inclusive = (id: number) => (ticks.get(id) ?? 0) * msPerTick;
		return { ...frames, nodes, windowMs, inclusive };
	} finally {
		await sampler.dispose();
	}
}
