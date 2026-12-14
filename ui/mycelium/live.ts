// Shared background for Rooms and the documentation site. Touch-first
// devices use the plain page background. Desktop threads grow once, then
// react to the pointer and occasional runs of light. Network and GPU data
// belong here; activity.ts owns when animation work may run.

/// <reference lib="dom" />

import { Activity } from "./activity.ts";
import { readColors } from "../gpu/color.ts";
import { FrameGate, keepOnPageDevice } from "../gpu/device.ts";
import { grow, type Links, linksOf, type Network, READING } from "./network.ts";
import { modalCoversGround, onOpenGround } from "./open_ground.ts";
import { runAlong, TRAIL, WAVE_BAND, WAVE_REACH, WAVE_SPEED, waveAlong } from "./light.ts";
import { GroundRenderer, type PlaneLook, type Sheet } from "./renderer.ts";
import { RUN_SLOTS, WAVE_SLOTS } from "./shader.ts";

/** First visit to a tab: how long the network takes to grow in, in ms. */
const GROW_MS = 800;
/** How long the growing front takes to cool once growth ends, in ms. */
const COOL_MS = 500;
/** How long the threads take to fade in when the page is an arrival, and
 * when it is one more page in a tab that has seen them. */
const ARRIVE_MS = 1200;
const RETURN_MS = 300;
/** One slow breath of the threads, in and out, in ms. */
const BREATH_MS = 18000;
const GROWN_KEY = "glowcap.mycelium.grown";
/** How long the light under the mouse takes to rise once it is back over
 * open ground, and to fade once it rests, in ms. */
const RISE_MS = 260;
const LINGER = 1600;
/** How far the near plane moves against the pointer, at most, in CSS pixels.
 * Its canvas reaches this far past every edge, so moving it bares nothing. */
const PARALLAX = 5;
/** How long the near plane takes to follow the pointer, so it drifts rather
 * than jitters with every move. */
const PARALLAX_EASE = "translate 1.6s cubic-bezier(.2, .6, .2, 1)";
/** The share of ambient effects that run along a thread. */
const RUN_SHARE = 0.55;
/** A run of light: the shortest thread it runs on, how much of the thread it
 * covers, and its speed in pixels per ms, all in CSS pixels. */
const RUN = { shortest: 200, length: 900, speed: [0.45, 0.65] } as const;
/** A run surges as it goes, the way cytoplasm streams: its speed swings this
 * share above and below its own on a period of 2π × SURGE_MS. */
const SURGE = 0.35;
const SURGE_MS = 130;
/** Ambient light starts outside this ellipse around the reading, as a share
 * of the half window, on threads at least this wide. */
const OUTSKIRT = 0.55;
const RUN_WIDTH = 0.45;
const FLICKER_WIDTH = 0.3;
/** Ignore small height changes from browser chrome. A resize regrows only
 * past this change in height, in CSS pixels, after this quiet, in ms. */
const RESIZE_SLACK = 140;
const RESIZE_QUIET = 220;
/** How much of their light the threads keep while dimmed, and how long
 * they take to dim, in ms. */
const DIM = 0.3;
const DIM_MS = 800;

/** The planes of threads, far to near. Each grows for a window `grown` times
 * the real one and is drawn shrunk to fit, so a far plane is finer and
 * denser and a near one is coarser. Only the middle plane carries light, the
 * way only one depth is in focus. The near plane has a canvas of its own,
 * kept to the edges of the window, blurred by `blur` CSS pixels, and moving
 * a little against the pointer.
 *
 * On a page that drifts, each plane rises `rise` CSS pixels over the whole
 * of the scroll, nearer ones more, as nearer things do, and all far less
 * than the page, so the ground stays behind it. The far plane then has a
 * canvas of its own too, since it no longer moves with the focal one. */
const PLANES = [
	{ grown: 1.5, alpha: 0.5, blur: 0, fuzz: false, rise: 28 },
	{ grown: 1, alpha: 1, blur: 0, fuzz: true, rise: 64 },
	{ grown: 0.5, alpha: 0.4, blur: 1.4, fuzz: true, rise: 150 },
] as const;
const FAR = 0;
const FOCUS = 1;
const NEAR = 2;
/** The threads' color and their light's, from ui/tokens.css. */
const COLORS = { thread: "--mycelium", light: "--mycelium-pulse" } as const;

/** How far a run has gone after `ms`, in units of its own speed. Its pace
 * swings with the surge but never stops or turns back. */
function surged(ms: number): number {
	return ms + SURGE * SURGE_MS * (1 - Math.cos(ms / SURGE_MS));
}

export interface Mycelium {
	/** Send a point of light along a thread. Ignored under reduced motion. */
	pulse(): void;
	/** Fade the threads down and stop their life of their own. Ignored while
	 * dimmed. */
	dim(): void;
	/** Undo `dim()`: the threads fade back up while the same network grows in
	 * again from the edges. Under reduced motion or in a hidden tab only the
	 * fade runs. Ignored unless dimmed. */
	regrow(): void;
	/** Remove the canvases and stop every timer and listener. */
	stop(): void;
}

interface MyceliumOptions {
	/** Treat this load as an arrival, whatever the tab has seen. A page that
	 * is opened rather than navigated to, as Rooms is, says so. */
	arriving?: boolean;
	/** Rise a little as the page scrolls, as ground seen through it would. A
	 * page that scrolls past its ground, as the site's do, says so. */
	drift?: boolean;
}

/** A canvas in the window-sized box that masks it, its WebGPU context, how
 * far it reaches past every edge of the window, and how far it rises over the
 * whole of the scroll, in CSS pixels. */
interface Layer {
	box: HTMLDivElement;
	canvas: HTMLCanvasElement;
	context: GPUCanvasContext;
	side: number;
	rise: number;
}

/** A canvas fixed under the content, reaching `side` CSS pixels past every
 * edge and, since it rises `rise` with the scroll, that much more past the
 * bottom, so moving it bares nothing. `middle` is how much of it shows in
 * the middle of the window, where the reading is. The mask is the window's,
 * on a box that holds the canvas, so it stays over the reading while the
 * canvas moves under it. Null if the browser gives no WebGPU context. */
function fixedLayer(name: string, middle: number, rise: number, side = 0): Layer | null {
	const canvas = document.createElement("canvas");
	const context = canvas.getContext("webgpu") as GPUCanvasContext | null;
	if (context === null) return null;
	canvas.className = name;
	Object.assign(canvas.style, {
		position: "absolute",
		left: `${-side}px`,
		top: `${-side}px`,
		width: `calc(100% + ${2 * side}px)`,
		height: `calc(100% + ${2 * side + rise}px)`,
	});
	const box = document.createElement("div");
	box.setAttribute("aria-hidden", "true");
	const at = `50% ${READING.y * 100}%`;
	const mask = `radial-gradient(ellipse 62% 56% at ${at}, rgb(0 0 0 / ${middle}), ` +
		`rgb(0 0 0 / ${Math.min(1, middle * 2)}) 55%, #000 96%)`;
	Object.assign(box.style, { position: "fixed", inset: "0", zIndex: "-1", pointerEvents: "none", maskImage: mask });
	box.style.setProperty("-webkit-mask-image", mask);
	box.append(canvas);
	return { box, canvas, context, side, rise };
}

/** Start the mycelium under the page. Resolves to null, with nothing added
 * to the page, on touch-first devices or when the browser cannot draw it. */
export async function startMycelium(options: MyceliumOptions = {}): Promise<Mycelium | null> {
	// Avoid network growth, GPU setup, and full-screen compositing on phones
	// and tablets. Viewport width alone would miss a tablet in landscape.
	if (!matchMedia("(hover: hover) and (pointer: fine)").matches) return null;
	const drifts = options.drift === true;
	const riseOf = (k: number) => (drifts ? PLANES[k].rise : 0);
	const far = drifts ? fixedLayer("mycelium-far", 0.22, riseOf(FAR)) : null;
	const mid = fixedLayer("mycelium", 0.22, riseOf(FOCUS));
	// Out of focus, it would only blur the reading, so none of it reaches the
	// middle of the window.
	const near = fixedLayer("mycelium-near", 0, riseOf(NEAR), PARALLAX);
	// Light draws the eye, so less of it reaches the text than of the threads.
	// It lies on the focal plane, so it reaches and rises as the threads do.
	const light = fixedLayer("mycelium-light", 0.08, riseOf(FOCUS));
	if ((drifts && far === null) || mid === null || near === null || light === null) return null;
	// The canvas each plane is drawn on, far to near, and the canvases shown,
	// the planes' first.
	const planeLayers = [far ?? mid, mid, near];
	const sheetLayers = [...new Set(planeLayers)];
	const shown = [...sheetLayers, light];
	const read = readColors(document.body, COLORS);
	if (read === null) return null;
	let colors = read;

	let renderer: GroundRenderer | null = null;
	let device: GPUDevice | null = null;
	const gate = new FrameGate();
	let activity: Activity | null = null;
	const release = await keepOnPageDevice({
		mount: (mounted, format) => {
			try {
				renderer = new GroundRenderer(mounted, format);
			} catch {
				// tolerant: a device that refuses the pipelines draws no threads.
				return false;
			}
			device = mounted;
			for (const { context } of shown) context.configure({ device: mounted, format, alphaMode: "premultiplied" });
			return true;
		},
		lost: () => {
			renderer?.destroy();
			renderer = null;
			device = null;
			gate.reset();
			activity?.refresh();
		},
		// Drawn again whole, with whatever light was alight left out.
		relit: () => {
			renderer!.load(planes, FOCUS);
			links = null;
			waves.length = 0;
			runs.length = 0;
			growth = null;
			activity?.refresh();
		},
	});
	if (release === null) return null;
	document.body.prepend(...shown.map((l) => l.box));
	near.canvas.style.transition = PARALLAX_EASE;

	const still = matchMedia("(prefers-reduced-motion: reduce)");
	const scale = Math.min(2, devicePixelRatio || 1);
	let planes: Network[] = [];
	// The focal plane, which the light runs through, and its neighbors along
	// the threads, found when the first wave needs them.
	let focus: Network | null = null;
	let links: Links | null = null;
	let size = { w: 0, h: 0 };
	let paintedUpTo = -1;
	// When the growth in progress on an arrival began.
	let growth: number | null = null;
	// The waves and runs alight, each in the slot its layout is written to.
	const waves: { slot: number; at: number; reach: number; peak: number }[] = [];
	const runs: { slot: number; at: number; speed: number; length: number }[] = [];
	// Where the mouse last moved over open ground, when, since when it has
	// been there without leaving for content, and whether it has left.
	const mouse = { x: 0, y: 0, at: -Infinity, since: -Infinity, away: true };
	// How far the threads have risen with the scroll, in CSS pixels. The mouse
	// is over the threads where they are now, so it is moved by as much.
	let risen = 0;

	const sheetOf = ({ context, side, rise }: Layer): Sheet => ({
		context,
		w: size.w + 2 * side,
		h: size.h + 2 * side + rise,
		origin: { x: side, y: side },
	});
	const sheets = (): Sheet[] => sheetLayers.map(sheetOf);
	const lightSheet = () => sheetOf(light);
	const looks: PlaneLook[] = PLANES.map((p, k) => ({
		sheet: sheetLayers.indexOf(planeLayers[k]),
		shrink: 1 / p.grown,
		alpha: p.alpha,
		blur: p.blur * scale,
	}));

	const fit = (layer: Layer) => {
		const { w, h } = sheetOf(layer);
		layer.canvas.width = Math.round(w * scale);
		layer.canvas.height = Math.round(h * scale);
	};

	// Every plane, each grown up to its step in `upTo`.
	const drawPlanes = (upTo: number[]) => renderer?.paint(sheets(), looks, upTo, colors.thread, scale);
	const paint = () => drawPlanes(planes.map((plane) => plane.steps));

	const lively = () => activity?.active === true && focus !== null;
	const wake = () => activity?.wake();

	// One frame of light: the mouse's, the growing front's, and every wave
	// and run alight. The last frame of any of them draws it gone, so the
	// light canvas is left empty when it rests.
	const frame = (now: number) => {
		if (renderer === null || device === null || focus === null) return false;
		// A dialog covers the ground, so no frame is drawn and none is asked
		// for. Waves and runs alight stay where they are until the dialog
		// closes and `uncover` asks for the frame that draws them on.
		if (modalCoversGround()) return false;
		// The light waits a display frame for the device rather than queue
		// behind it. Asking again is the same as still being busy.
		if (gate.busy) return true;
		let busy = false;
		const resting = now - mouse.at;
		let hover = 0;
		if (resting < LINGER) {
			hover = (1 - resting / LINGER) ** 3 * Math.min(1, (now - mouse.since) / RISE_MS);
			busy = true;
		}
		let upTo = 0;
		let front = 0;
		if (growth !== null) {
			// Every plane grows in step with the focal one.
			const t = Math.min(1, (now - growth) / GROW_MS);
			upTo = Math.round((1 - (1 - t) ** 2) * focus.steps);
			const steps = focus.steps;
			if (upTo !== paintedUpTo) {
				drawPlanes(planes.map((plane) => Math.round((upTo / steps) * plane.steps)));
				paintedUpTo = upTo;
			}
			const cooling = Math.max(0, now - growth - GROW_MS) / COOL_MS;
			front = 1 - Math.min(1, cooling);
			if (cooling >= 1) growth = null;
			busy = true;
		}
		const alight = [];
		for (let k = waves.length - 1; k >= 0; k--) {
			const wave = waves[k];
			const elapsed = now - wave.at;
			const edge = elapsed * WAVE_SPEED;
			if (edge - WAVE_BAND > wave.reach) {
				waves.splice(k, 1);
				continue;
			}
			// A short swell at the start, so a wave arrives instead of popping on.
			alight.push({ slot: wave.slot, edge, reach: wave.reach, strength: wave.peak * Math.min(1, elapsed / 60) });
			busy = true;
		}
		const running = [];
		for (let k = runs.length - 1; k >= 0; k--) {
			const run = runs[k];
			const head = run.speed * surged(now - run.at);
			// A run is alight until it has run off the end of its thread and its
			// trail has followed.
			if (head - run.length > TRAIL) {
				runs.splice(k, 1);
				continue;
			}
			running.push({ slot: run.slot, head, running: head < run.length });
			busy = true;
		}
		renderer.light(lightSheet(), { mouse, hover, upTo, front, waves: alight, runs: running }, colors.light, scale);
		gate.submitted(device);
		return busy;
	};

	const rebuild = (animate: boolean) => {
		activity?.cancelFrame();
		paintedUpTo = -1;
		size = { w: innerWidth, h: innerHeight };
		for (const l of shown) fit(l);
		lift();
		planes = PLANES.map((p) => grow(size.w * p.grown, size.h * p.grown, p.fuzz));
		focus = planes[FOCUS];
		links = null;
		waves.length = 0;
		runs.length = 0;
		renderer?.load(planes, FOCUS);
		// A new size can cross a width where the tokens change.
		colors = readColors(document.body, COLORS) ?? colors;
		if (animate) {
			growth = performance.now();
			wake();
		} else {
			growth = null;
			paint();
		}
	};

	// Grow the network already there in again, from nothing.
	const replay = () => {
		activity?.cancelFrame();
		paintedUpTo = -1;
		drawPlanes(planes.map(() => -1));
		waves.length = 0;
		runs.length = 0;
		growth = performance.now();
		wake();
	};

	// A point toward the edges of the window, away from the reading, on a
	// thread at least `minWidth` wide. -1 if none turned up.
	const outskirt = (net: Network, minWidth: number): number => {
		for (let tries = 0; tries < 60; tries++) {
			const i = Math.floor(Math.random() * net.count);
			const x = net.x[i];
			// Where the point is in the window, risen with the scroll.
			const y = net.y[i] - risen;
			const dx = (x - size.w * READING.x) / (size.w / 2);
			const dy = (y - size.h * READING.y) / (size.h / 2);
			const inside = x >= 0 && y >= 0 && x <= size.w && y <= size.h;
			if (inside && dx * dx + dy * dy > OUTSKIRT && net.width[i] >= minWidth && net.hair[i] === 0) return i;
		}
		return -1;
	};

	// The slot a new light takes: a free one, or the oldest light's, which it
	// then replaces.
	const slotFor = (lights: { slot: number }[], slots: number): number => {
		for (let slot = 0; slot < slots; slot++) if (!lights.some((l) => l.slot === slot)) return slot;
		return lights.shift()!.slot;
	};

	const startWave = (net: Network, from: number, reach: number, peak: number) => {
		if (renderer === null) return;
		links ??= linksOf(net);
		const slot = slotFor(waves, WAVE_SLOTS);
		renderer.setWave(slot, waveAlong(net, links, from, reach));
		waves.push({ slot, at: performance.now(), reach, peak });
		wake();
	};

	const pulse = () => {
		if (!lively() || renderer === null || modalCoversGround()) return;
		const net = focus!;
		const end = outskirt(net, RUN_WIDTH);
		if (end < 0 || net.reach[end] < RUN.shortest) return;
		const path = runAlong(net, end, RUN.length);
		const slot = slotFor(runs, RUN_SLOTS);
		if (!renderer.setRun(slot, path.threads)) return;
		const [slow, fast] = RUN.speed;
		const speed = slow + Math.random() * (fast - slow);
		runs.push({ slot, at: performance.now(), speed, length: path.length });
		wake();
	};

	// A small wave that starts by itself, dimmer and shorter than one from a
	// touch. Seeing one is how a reader learns that touching makes one.
	const flicker = () => {
		if (!lively() || modalCoversGround()) return;
		const from = outskirt(focus!, FLICKER_WIDTH);
		if (from >= 0) startWave(focus!, from, 220 + Math.random() * 160, 0.55);
	};

	const touch = (event: PointerEvent) => {
		if (!lively() || event.button > 0 || !onOpenGround(event.target)) return;
		const from = focus!.nearest(event.clientX, event.clientY + risen);
		if (from >= 0) startWave(focus!, from, WAVE_REACH, 1);
	};

	const hover = (event: PointerEvent) => {
		if (event.pointerType !== "mouse" || !lively()) return;
		const now = performance.now();
		// Over content the light is left to fade where it was, and it rises
		// again, not all at once, when the mouse comes back to open ground.
		// The near plane holds still too, so reading never moves it.
		if (!onOpenGround(event.target)) {
			mouse.away = true;
			return;
		}
		if (mouse.away || now - mouse.at > LINGER) mouse.since = now;
		mouse.away = false;
		mouse.x = event.clientX;
		mouse.y = event.clientY + risen;
		mouse.at = now;
		const dx = (event.clientX / size.w - 0.5) * 2;
		const dy = (event.clientY / size.h - 0.5) * 2;
		near.canvas.style.translate = `${-dx * PARALLAX}px ${-dy * PARALLAX}px`;
		wake();
	};

	// Rise by the share of the page scrolled past, so a long page moves the
	// ground no farther than a short one. Moved by the compositor, never
	// redrawn. The pointer's parallax is the near plane's `translate`, which
	// eases, and the scroll its `transform`, which keeps up. The mouse has
	// not moved, so its light, which draws every frame while it shows, stays
	// under it as the threads pass.
	let liftFrame = 0;
	const lift = () => {
		if (!drifts) return;
		const room = document.documentElement.scrollHeight - innerHeight;
		const share = still.matches || room <= 0 ? 0 : Math.min(1, Math.max(0, scrollY / room));
		mouse.y += share * mid.rise - risen;
		risen = share * mid.rise;
		for (const { canvas, rise } of shown) canvas.style.transform = `translateY(${-share * rise}px)`;
	};
	const onScroll = () => {
		if (liftFrame !== 0) return;
		liftFrame = requestAnimationFrame(() => {
			liftFrame = 0;
			lift();
		});
	};

	let stopped = false;
	let arrival = options.arriving === true;
	try {
		arrival ||= sessionStorage.getItem(GROWN_KEY) === null;
		sessionStorage.setItem(GROWN_KEY, "1");
	} catch (_) {
		// tolerant: no storage means no memory of a first visit, so it never grows in
	}

	// The threads fade in, then breathe very slowly. The compositor runs the
	// fades, so they cost no drawing. A fade is not motion, so it runs for
	// everyone. An arrival rises early and settles slowly, so the growth is
	// not spent in the dark.
	let rest = still.matches ? 1 : 0.82;
	const depths = sheetLayers.map(({ canvas }) => canvas);
	// The fades that hold each shown canvas where it is, and the timer that
	// moves the breath once the threads are fully up.
	let fades: Animation[] = [];
	let breathBegan = 0;
	let dimmed = false;
	// The near plane breathes half a breath behind, so the depths move apart,
	// and holds at rest until its breath begins. Each breath eases in and out.
	const breathe = (began: number) => {
		if (!lively() || dimmed || stopped) return;
		breathBegan = began;
		for (const canvas of depths) canvas.style.opacity = String(rest);
		for (const fade of fades.slice(0, depths.length)) fade.cancel();
		activity?.breathe();
	};

	// Each shown canvas fades from `from` to `level` of its full light.
	const fadeTo = (from: readonly (number | string)[], level: number, timing: KeyframeAnimationOptions) => {
		fades = shown.map((l, k) =>
			l.canvas.animate([{ opacity: from[k] }, { opacity: (l === light ? 1 : rest) * level }], {
				...timing,
				fill: "forwards",
			})
		);
		const mine = fades;
		mine[0].finished.then(() => {
			if (still.matches || stopped || dimmed || fades !== mine) return;
			breathe(performance.now());
		}, () => {
			// tolerant: a fade cancelled by stop(), dim(), or regrow() leaves nothing to breathe
		});
	};
	// Stop every fade and the breath, and say where each canvas stood.
	const halt = () => {
		const from = shown.map(({ canvas }) => getComputedStyle(canvas).opacity);
		for (const a of fades) a.cancel();
		activity?.cancelBreath();
		return from;
	};
	activity = new Activity({
		ready: () => renderer !== null,
		frame,
		ambient: () => {
			if (Math.random() < RUN_SHARE) pulse();
			else flicker();
		},
		breath: (now) => {
			depths.forEach((canvas) => {
				const t = (now - breathBegan) / (BREATH_MS / 2) - (canvas === near.canvas ? 1 : 0);
				if (t < 0) return;
				const x = Math.floor(t) % 2 === 0 ? t % 1 : 1 - (t % 1);
				canvas.style.opacity = String(rest + ((1 - rest) * (1 - Math.cos(Math.PI * x))) / 2);
			});
		},
		suspend: () => {
			growth = null;
			waves.length = 0;
			runs.length = 0;
			mouse.at = -Infinity;
			for (const fade of fades) fade.cancel();
			rest = still.matches ? 1 : 0.82;
			for (const l of shown) l.canvas.style.opacity = String((l === light ? 1 : rest) * (dimmed ? DIM : 1));
			if (!document.hidden && renderer !== null) {
				paint();
				renderer.light(
					lightSheet(),
					{ mouse, hover: 0, upTo: 0, front: 0, waves: [], runs: [] },
					colors.light,
					scale,
				);
			}
		},
		resume: () => {
			activity?.scheduleAmbient();
			breathe(performance.now());
		},
	});
	rebuild(arrival && activity.active && !modalCoversGround());
	activity.scheduleAmbient(arrival ? GROW_MS + COOL_MS + 400 : 1200);

	const arriving = {
		duration: ARRIVE_MS,
		easing: "cubic-bezier(.25, .5, .3, 1)",
	};
	fadeTo(
		shown.map(() => 0),
		1,
		arrival ? arriving : { duration: RETURN_MS, easing: "cubic-bezier(.4, 0, .2, 1)" },
	);

	const dim = () => {
		if (dimmed || stopped) return;
		dimmed = true;
		activity?.setDimmed(true);
		fadeTo(halt(), DIM, { duration: DIM_MS, easing: "cubic-bezier(.4, 0, .2, 1)" });
	};

	const regrow = () => {
		if (!dimmed || stopped) return;
		dimmed = false;
		activity?.setDimmed(false);
		const from = halt();
		const growing = lively() && !modalCoversGround();
		if (growing) replay();
		fadeTo(from, 1, arriving);
		activity?.scheduleAmbient(growing ? GROW_MS + COOL_MS + 400 : 1200);
	};

	let resizing: ReturnType<typeof setTimeout> | undefined;
	const onResize = () => {
		clearTimeout(resizing);
		resizing = setTimeout(() => {
			if (innerWidth !== size.w || Math.abs(innerHeight - size.h) > RESIZE_SLACK) rebuild(false);
		}, RESIZE_QUIET);
	};
	const recolor = () => {
		paintedUpTo = -1;
		colors = readColors(document.body, COLORS) ?? colors;
		if (growth === null) paint();
	};
	const themes = new MutationObserver(recolor);
	themes.observe(document.documentElement, { attributes: true, attributeFilter: ["data-theme", "class"] });
	addEventListener("resize", onResize);
	addEventListener("pointermove", hover, { passive: true });
	addEventListener("pointerdown", touch, { passive: true });
	// A dialog's `close` does not bubble, so it is heard on the way down.
	const uncover = (e: Event) => {
		if (e.target instanceof HTMLDialogElement) wake();
	};
	document.addEventListener("close", uncover, true);
	if (drifts) {
		addEventListener("scroll", onScroll, { passive: true });
		still.addEventListener("change", lift);
	}

	return {
		pulse,
		dim,
		regrow,
		stop() {
			stopped = true;
			release();
			activity?.stop();
			for (const a of fades) a.cancel();
			clearTimeout(resizing);
			themes.disconnect();
			removeEventListener("resize", onResize);
			removeEventListener("pointermove", hover);
			removeEventListener("pointerdown", touch);
			document.removeEventListener("close", uncover, true);
			removeEventListener("scroll", onScroll);
			still.removeEventListener("change", lift);
			cancelAnimationFrame(liftFrame);
			for (const { box, context } of shown) {
				context.unconfigure();
				box.remove();
			}
			// The buffers are the threads' and go with them; the device is the
			// page's and stays.
			renderer?.destroy();
			renderer = null;
		},
	};
}
