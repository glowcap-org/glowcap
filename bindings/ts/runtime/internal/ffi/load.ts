// Internal: how every archive loader finds its shared library.
//
// Each loader under this folder opens exactly one archive through the runtime
// FFI seam. This module holds the one piece they all share: resolving a
// built archive's path. Nothing here is public.
//
// Publishable cascade (ADR-0023; see `c-abi-resolve.json` and
// `bindings/README.md`):
//   1. `GLOWCAP_LIB_DIR` (configure) never downloads.
//   2. Abi-versioned download cache: a language-native fetch (HTTP + tar) that
//      ships inside this package; no monorepo operator shell helper required.
//   3. In-tree `zig-out/lib` when a glowcap checkout is discoverable (dev only).
//   4. Bare library name (OS dynamic-linker search), refused on Windows and
//      macOS, whose loaders also search the working directory for one.
//
// Deno without `--allow-env` / `--allow-read` / `--allow-net` / `--allow-write`
// / `--allow-run` degrades to the next rung instead of failing.
//
// The resolver prints only the notice that it is downloading. A soft failure
// or the bare-name fallback becomes a resolution note (`resolution_notes.ts`):
// a `library-resolution` event in `takeRuntimeFailures()`, and the cause a
// failed load of the resolved path names.

import { ffi, injected_adapter_key } from "./runtime.ts";
import { noteResolution, resolveNoting } from "./resolution_notes.ts";
import { archiveListingViolation } from "./archive_hygiene.ts";
import { libFile } from "./surface.ts";
import { sha256File } from "./release_checksum.ts";
import { curlTransportArgs, failArchiveSecurity, HardFailError, requireSecureReleaseUrl } from "./release_security.ts";
import releaseContract from "./c-abi-resolve.json" with { type: "json" };

// The host built-ins the cascade rides. Static imports (not top-level await)
// so this module ships no top-level await: a browser bundle flattens every
// module's top-level await into one file and the runtime's import graph
// deadlocks around one. A browser build maps these `node:*` specifiers to
// empty stubs (`bindings/ts/web/browser-bundle.json`); the injected-adapter
// guard below sets `host` to null there, so the stubs are imported but never
// used. Under Deno and Bun they resolve to the real built-ins.
import nodeProcess from "node:process";
import * as nodeFs from "node:fs";
import * as nodePath from "node:path";
import * as nodeUrl from "node:url";
import * as nodeChildProcess from "node:child_process";

// The shape of the host built-ins the cascade rides. Under the wasm adapter
// (ADR-0034) `dlopen` ignores paths entirely, so `libPath` returns the bare
// stem and none of these are touched; Deno and Bun use the real built-ins,
// and every rung below keeps its synchronous shape.
type HostModules = {
	process: typeof import("node:process");
	fs: typeof import("node:fs");
	path: typeof import("node:path");
	url: typeof import("node:url");
	childProcess: typeof import("node:child_process");
};

// An injected adapter (the wasm browser binding, ADR-0034) means `dlopen`
// ignores paths and there is no archive cascade to run, so `host` is null and
// the stubbed `node:*` imports above are never touched. Deno and Bun get the
// real built-ins. No top-level await: see the import note above.
const host: HostModules | null = (globalThis as Record<symbol, unknown>)[injected_adapter_key] !== undefined ? null : {
	process: nodeProcess,
	fs: nodeFs,
	path: nodePath,
	url: nodeUrl,
	childProcess: nodeChildProcess,
};

// Call-syntax aliases for the cascade's rungs. Every use sits beneath
// `libPath`'s browser early-return, so a null host can never reach one.
function hostOnly(): never {
	throw new Error("glowcap archive resolution needs a host runtime (Deno/Bun)");
}
const process = host?.process ??
	// The host abstraction supplies only the fields the binding reads, and the
	// full `node:process` surface is the outside world's, unknown here.
	({
		env: {} as Record<string, string | undefined>,
		arch: "",
		platform: "",
		pid: 0,
	} as unknown as typeof import("node:process"));
const existsSync = host?.fs.existsSync ?? hostOnly;
const mkdirSync = host?.fs.mkdirSync ?? hostOnly;
const readFileSync = host?.fs.readFileSync ?? hostOnly;
const renameSync = host?.fs.renameSync ?? hostOnly;
const rmSync = host?.fs.rmSync ?? hostOnly;
const lstatSync = host?.fs.lstatSync ?? hostOnly;
const dirname = host?.path.dirname ?? hostOnly;
const join = host?.path.join ?? hostOnly;
const fileURLToPath = host?.url.fileURLToPath ?? hostOnly;
const spawnSync = host?.childProcess.spawnSync ?? hostOnly;

const syncWaitCell: Int32Array | null = typeof SharedArrayBuffer === "function" && typeof Atomics.wait === "function"
	? new Int32Array(new SharedArrayBuffer(4))
	: null;

function sleepSync(ms: number): boolean {
	if (syncWaitCell != null) {
		try {
			Atomics.wait(syncWaitCell, 0, 0, ms);
			return true;
		} catch {
			// Some embedders expose SharedArrayBuffer but forbid blocking waits on
			// this thread. The archive loader is synchronous by contract, so the
			// caller degrades to the next archive-resolution rung rather than
			// burning CPU.
		}
	}
	return false;
}

function envGranted(variable: string): boolean {
	const deno = (globalThis as {
		Deno?: {
			permissions?: {
				querySync(d: { name: "env"; variable: string }): { state: string };
			};
		};
	}).Deno;
	if (deno?.permissions?.querySync) {
		return deno.permissions.querySync({ name: "env", variable }).state ===
			"granted";
	}
	return true;
}

function envVar(name: string): string | null {
	if (!envGranted(name)) return null;
	try {
		const v = process.env[name];
		return v !== undefined && v.length > 0 ? v : null;
	} catch {
		return null;
	}
}

function envTruthy(name: string): boolean {
	const v = envVar(name);
	if (v === null) return false;
	const lower = v.trim().toLowerCase();
	return lower === "1" || lower === "true" || lower === "yes";
}

type Contract = {
	abi_version: string;
	default_release_base_url: string;
	tarball_template: string;
	release_tag_template: string;
	cache_layout: string;
	version_header: string;
	checkout_marker: string;
	package_copies: string[];
	marker_shared_stem: string;
	bare_name_refused_os: string[];
	user_agent: string;
	max_tarball_bytes: number;
	max_sums_bytes: number;
	extract_prefix: string;
	require_https: boolean;
	require_checksum: boolean;
};

function packageDir(): string | null {
	// JSR modules keep their HTTP URL. Only file modules can belong to a checkout.
	if (!import.meta.url.startsWith("file:")) return null;
	return dirname(fileURLToPath(import.meta.url));
}

let cachedContract: Contract | null = null;

function requireField<T>(
	raw: Record<string, unknown>,
	key: keyof Contract,
): T {
	if (!(key in raw) || raw[key as string] === undefined || raw[key as string] === null) {
		throw new Error(`c-abi-resolve.json missing required field ${String(key)}`);
	}
	return raw[key as string] as T;
}

function loadContract(): Contract {
	if (cachedContract !== null) return cachedContract;
	// Importing the packaged contract works for remote JSR modules and local files.
	const raw: Record<string, unknown> = releaseContract;
	cachedContract = {
		abi_version: requireField(raw, "abi_version"),
		default_release_base_url: requireField(raw, "default_release_base_url"),
		tarball_template: requireField(raw, "tarball_template"),
		release_tag_template: requireField(raw, "release_tag_template"),
		cache_layout: requireField(raw, "cache_layout"),
		version_header: requireField(raw, "version_header"),
		checkout_marker: requireField(raw, "checkout_marker"),
		package_copies: requireField(raw, "package_copies"),
		marker_shared_stem: requireField(raw, "marker_shared_stem"),
		bare_name_refused_os: requireField(raw, "bare_name_refused_os"),
		user_agent: requireField(raw, "user_agent"),
		max_tarball_bytes: requireField(raw, "max_tarball_bytes"),
		max_sums_bytes: requireField(raw, "max_sums_bytes"),
		extract_prefix: requireField(raw, "extract_prefix"),
		require_https: requireField(raw, "require_https"),
		require_checksum: requireField(raw, "require_checksum"),
	};
	if (cachedContract.require_https !== true) {
		throw new Error("c-abi-resolve.json: require_https must be true");
	}
	if (cachedContract.require_checksum !== true) {
		throw new Error("c-abi-resolve.json: require_checksum must be true");
	}
	return cachedContract;
}

/**
 * Cold-cache network gate: a package outside a checkout downloads its version
 * unless GLOWCAP_SKIP_DOWNLOAD. A checkout downloads only with GLOWCAP_DOWNLOAD.
 */
function wantReleaseFetch(devRoot: string | null): boolean {
	if (devRoot === null) {
		return !envTruthy("GLOWCAP_SKIP_DOWNLOAD");
	}
	return envTruthy("GLOWCAP_DOWNLOAD");
}

function applyContractTemplate(
	tmpl: string,
	version: string,
	target: string,
	cacheBasePath = "",
): string {
	return tmpl
		.replaceAll("{version}", version)
		.replaceAll("{target}", target)
		.replaceAll("{cache_base}", cacheBasePath);
}

/** The checkout this module runs from. Only the position of a package in a
 * checkout counts, the directory that holds its copy of the contract. A search through every directory above would let whoever
 * can write to one of them, such as a shared temporary directory holding an
 * installed package, supply the libraries this process loads. */
export function findDevRoot(moduleDir: string | null = packageDir()): string | null {
	if (moduleDir === null || host === null) return null;
	const contract = loadContract();
	for (const copy of contract.package_copies) {
		const position = dirname(copy);
		const root = join(moduleDir, ...position.split("/").map(() => ".."));
		if (join(root, position) !== join(moduleDir)) continue;
		try {
			if (existsSync(join(root, contract.checkout_marker)) && existsSync(join(root, contract.version_header))) {
				return root;
			}
		} catch { /* no read permission */ }
	}
	return null;
}

function abiVersion(devRoot: string | null, contract: Contract): string {
	if (devRoot !== null) {
		try {
			const text = readFileSync(join(devRoot, contract.version_header), "utf8");
			const macro = (name: string, fallback: number): number => {
				const m = text.match(new RegExp(`^#define\\s+${name}\\s+(\\d+)\\s*$`, "m"));
				return m ? Number(m[1]) : fallback;
			};
			return `${macro("GLOWCAP_VERSION_MAJOR", 0)}.${macro("GLOWCAP_VERSION_MINOR", 1)}.${
				macro("GLOWCAP_VERSION_PATCH", 0)
			}`;
		} catch { /* fall through to contract pin */ }
	}
	return contract.abi_version;
}

function hostTargetTriple(): string {
	// Host aliases → zig build c-sdk-pack triples
	// (`tools/c-abi/c-abi-host-aliases.json`). Full corpus (string literals for
	// source_check per-port presence): "x86_64" "amd64" "x64" "aarch64" "arm64"
	// "macos" "darwin" "macosx" "Darwin" "linux" "Linux" "windows" "win32".
	// Node uses x64; others use amd64. Map both to x86_64.
	const archRaw: string = process.arch;
	const arch = archRaw === "x64" || archRaw === "amd64"
		? "x86_64"
		: archRaw === "arm64" || archRaw === "aarch64"
		? "aarch64"
		: archRaw;
	// darwin / Darwin / macosx → macos; linux / Linux → linux; win32 → windows.
	const platformRaw: string = process.platform;
	const zigOs = platformRaw === "darwin" || platformRaw === "macosx"
		? "macos"
		: platformRaw === "win32"
		? "windows"
		: platformRaw === "linux"
		? "linux"
		: platformRaw;
	return `${arch}-${zigOs}`;
}

/** An ambient cache path must resolve independently of the working directory and current drive. */
export function isCompleteCachePath(location: string, paths: typeof nodePath.posix = nodePath): boolean {
	return paths.isAbsolute(location) && (paths.sep === "/" || paths.parse(location).root.length > 1);
}

function cacheBase(): string | null {
	const override = envVar("GLOWCAP_CACHE_DIR");
	if (override !== null) return override;
	for (const name of ["XDG_CACHE_HOME", "HOME", "USERPROFILE"]) {
		const location = envVar(name);
		if (location !== null && isCompleteCachePath(location)) {
			return join(location, name === "XDG_CACHE_HOME" ? "glowcap/c-abi" : ".cache/glowcap/c-abi");
		}
	}
	return null;
}

function cacheLibDir(
	contract: Contract,
	version: string,
	target: string,
): string | null {
	const base = cacheBase();
	if (base === null) return null;
	return applyContractTemplate(contract.cache_layout, version, target, base);
}

function softFail(msg: string): void {
	if (envTruthy("GLOWCAP_STRICT")) {
		throw new Error(msg);
	}
	noteResolution(`${msg} (soft-fail)`);
}

export function curlDownload(
	url: string,
	dest: string,
	userAgent: string,
	maxBytes: number,
): boolean {
	const args = [
		"-q", // Ignore .curlrc: this loader owns transport and output policy.
		"-fsSL",
		...curlTransportArgs(url, envTruthy("GLOWCAP_ALLOW_INSECURE")),
		"--max-filesize",
		String(maxBytes),
		"-A",
		userAgent,
		"-o",
		dest,
		url,
	];
	return spawnSync("curl", args, { stdio: "ignore" }).status === 0;
}

/** List members, reject traversal/links under extract_prefix, then extract.
 * Refuse/link and extract failures hard-fail; tar list failure returns false
 * (tooling soft-fail at the caller).
 *
 * Exported so the C-ABI extract matrix can run this exact path (the listing
 * and the extract, with the environment this function builds) against
 * untrusted archives. Counting the environment's spelling in the source cannot
 * show that the environment reaching both subprocesses is the one intended. */
export function safeExtractPrefix(
	tarballPath: string,
	stage: string,
	prefix: string,
): boolean {
	// A minimal environment for both tar calls below. Spreading `process.env`
	// enumerates every variable, which Deno refuses under a scoped
	// `--allow-env`, and this module promises to degrade rather than throw.
	// `LC_ALL` is what the shared validator's two accepted layouts are
	// defined in.
	//
	// `TAR_OPTIONS` is neutralized by name rather than by omission. Node
	// replaces the environment when `env` is given, but Deno's compatibility
	// layer merges it with the parent's, so an untrusted `TAR_OPTIONS` survived
	// this object and hid members from the listing that the extract would
	// still have written. An empty value overrides it either way.
	const tarEnv = { LC_ALL: "C", PATH: envVar("PATH") ?? "", TAR_OPTIONS: "" };
	const listing = spawnSync("tar", ["--numeric-owner", "-tvzf", tarballPath], {
		encoding: "utf8",
		stdio: ["ignore", "pipe", "ignore"],
		env: tarEnv,
	});
	if (listing.status !== 0 || listing.stdout === null) return false;
	const violation = archiveListingViolation(listing.stdout, prefix);
	if (violation !== null) failArchiveSecurity(violation);
	const untar = spawnSync(
		"tar",
		["-xzf", tarballPath, "-C", stage, "--no-same-owner", prefix],
		{ stdio: "ignore", env: tarEnv },
	);
	if (untar.status !== 0) {
		failArchiveSecurity("tar extract failed");
	}
	return true;
}

// Never unlink the lock. All waiters must contend on the same inode.
// Deno file handles are not OS descriptors. Bun exposes a POSIX descriptor.
function cacheLock(path: string) {
	if (typeof Deno !== "undefined") {
		const file = Deno.openSync(path, { append: true, create: true, mode: 0o600 });
		return { acquire: () => file.tryLockSync(true), close: () => file.close() };
	}
	const fs = host?.fs ?? hostOnly();
	const { flock } = ffi.dlopen(ffi.libSuffix() === "dylib" ? "libSystem.B.dylib" : "libc.so.6", {
		flock: { parameters: ["i32", "i32"], result: "i32" },
	});
	const fd = fs.openSync(path, "a", 0o600);
	return { acquire: () => flock(fd, 2 | 4) === 0, close: () => fs.closeSync(fd) }; // LOCK_EX | LOCK_NB
}

function fetchIntoCache(
	contract: Contract,
	version: string,
	target: string,
	cacheLib: string,
): void {
	const base = envVar("GLOWCAP_RELEASE_BASE_URL") ??
		contract.default_release_base_url;
	requireSecureReleaseUrl(base, envTruthy("GLOWCAP_ALLOW_INSECURE"));
	const userAgent = contract.user_agent;
	const maxBytes = contract.max_tarball_bytes;
	const maxSums = contract.max_sums_bytes;
	const extractPrefix = contract.extract_prefix;
	const tag = applyContractTemplate(contract.release_tag_template, version, target);
	const tarball = applyContractTemplate(contract.tarball_template, version, target);
	const url = `${base}/${tag}/${tarball}`;
	const cacheRoot = join(cacheLib, "..");
	const incoming = join(cacheRoot, ".incoming");
	let lock: ReturnType<typeof cacheLock> | undefined;
	let acquired = false;
	try {
		mkdirSync(cacheRoot, { recursive: true });
		lock = cacheLock(join(cacheRoot, ".install.lock"));
		const deadline = performance.now() + 30_000;
		while (!lock.acquire()) {
			if (performance.now() >= deadline || !sleepSync(100)) {
				softFail("could not wait for cache lock");
				return;
			}
		}
		acquired = true;
		if (existsSync(markerPath(cacheLib, contract))) return;
		rmSync(incoming, { recursive: true, force: true });
		mkdirSync(incoming);
		const stage = (host?.fs ?? hostOnly()).mkdtempSync(join(incoming, "ts-"));
		const tarballPath = join(stage, tarball);
		console.error(`glowcap: downloading ${url}`);
		if (!curlDownload(url, tarballPath, userAgent, maxBytes)) {
			softFail(`download failed: ${url}`);
			return;
		}

		const sumsUrl = `${base}/${tag}/SHA256SUMS`;
		const sumsPath = join(stage, "SHA256SUMS");
		if (!curlDownload(sumsUrl, sumsPath, userAgent, maxSums)) {
			failArchiveSecurity("checksum required before extract: SHA256SUMS download failed");
		}
		try {
			const lines = readFileSync(sumsPath, "utf8").split("\n");
			let expect: string | null = null;
			for (const line of lines) {
				const parts = line.trim().split(/\s+/);
				if (parts.length >= 2 && parts[1].replace(/^\*/, "") === tarball) {
					expect = parts[0].toLowerCase();
					break;
				}
			}
			if (expect === null) {
				failArchiveSecurity(`SHA256SUMS has no entry for ${tarball}`);
			}
			const got = sha256File(tarballPath);
			if (got !== expect) {
				failArchiveSecurity(`SHA256 mismatch for ${tarball}`);
			}
		} catch (err) {
			if (err instanceof HardFailError) throw err;
			failArchiveSecurity(`checksum required before extract: ${err}`);
		}

		if (!safeExtractPrefix(tarballPath, stage, extractPrefix)) {
			softFail("tar list failed");
			return;
		}
		const extracted = join(stage, extractPrefix);
		const marker = markerPath(extracted, contract);
		if (
			!lstatSync(extracted, { throwIfNoEntry: false })?.isDirectory() ||
			!lstatSync(marker, { throwIfNoEntry: false })?.isFile()
		) {
			failArchiveSecurity(`tarball missing shared library in ${extractPrefix}/`);
		}
		rmSync(cacheLib, { recursive: true, force: true });
		renameSync(extracted, cacheLib);
	} catch (err) {
		// Soft-fail: missing curl/tar, denied permissions, or I/O error.
		// HardFailError and STRICT always re-throw. Do not swallow them.
		if (err instanceof HardFailError) throw err;
		if (envTruthy("GLOWCAP_STRICT")) throw err;
		noteResolution(
			`could not fill the cache from ${url}: ${err instanceof Error ? err.message : String(err)} (soft-fail)`,
		);
	} finally {
		try {
			if (acquired) rmSync(incoming, { recursive: true, force: true });
		} finally {
			lock?.close();
		}
	}
}

function markerPath(dir: string, contract: Contract): string {
	return join(dir.replace(/\/$/, ""), libFile(contract.marker_shared_stem));
}

/** Whether a library named without a path is refused on `hostOs`, the system
 * half of a release target. The loaders there search the working directory for
 * one, so a library planted there would load. */
export function bareNameRefused(hostOs: string): boolean {
	return loadContract().bare_name_refused_os.includes(hostOs);
}

function libDir(): string | null {
	const override = envVar("GLOWCAP_LIB_DIR");
	if (override !== null) return override;

	const contract = loadContract();
	const devRoot = findDevRoot();
	const version = abiVersion(devRoot, contract);
	const target = hostTargetTriple();
	const cacheLib = cacheLibDir(contract, version, target);
	const zigOut = devRoot !== null ? join(devRoot, "zig-out/lib") : null;

	try {
		if (cacheLib !== null && existsSync(markerPath(cacheLib, contract))) {
			return cacheLib;
		}
	} catch { /* no read permission */ }

	let zigHasMarker = false;
	if (zigOut !== null) {
		try {
			zigHasMarker = existsSync(markerPath(zigOut, contract));
		} catch { /* no read permission */ }
	}

	if (zigHasMarker) {
		// GLOWCAP_DOWNLOAD refreshes the cache even when zig-out exists.
		if (cacheLib !== null && envTruthy("GLOWCAP_DOWNLOAD")) {
			fetchIntoCache(contract, version, target, cacheLib);
			try {
				if (existsSync(markerPath(cacheLib, contract))) return cacheLib;
			} catch { /* soft-fail */ }
		}
		return zigOut;
	}

	if (cacheLib !== null && wantReleaseFetch(devRoot)) {
		fetchIntoCache(contract, version, target, cacheLib);
		try {
			if (existsSync(markerPath(cacheLib, contract))) return cacheLib;
		} catch { /* soft-fail */ }
	}

	if (zigOut !== null) {
		try {
			return existsSync(zigOut) ? zigOut : null;
		} catch {
			return null;
		}
	}
	return null;
}

/** Resolve the shared library path for `stem`. The stem comes back unchanged when the active adapter does no filesystem
 * lookup. Otherwise the directory is `GLOWCAP_LIB_DIR`, the ABI-versioned cache, or a development checkout's
 * `zig-out/lib`, and resolution may fill the cache by downloading a release. With no directory the call throws on
 * Windows and macOS and returns the bare file name elsewhere. */
export function libPath(stem: string): string {
	// No host built-ins means no filesystem and no dlopen: the active adapter
	// is the wasm one (ADR-0034), whose `dlopen` ignores the path. Hand back
	// the stem before any cascade rung runs. The injected check is re-read
	// here, not just via `host`: a static import chain can evaluate this
	// module before the browser binding injects its adapter, so `host` may
	// have been built from the (stubbed) node imports; an injected adapter at
	// call time still means no cascade.
	if (
		host === null || (globalThis as Record<symbol, unknown>)[injected_adapter_key] !== undefined
	) {
		return stem;
	}
	return resolveNoting(() => {
		const file = libFile(stem);
		const dir = libDir();
		if (dir !== null) return `${dir.replace(/\/$/, "")}/${file}`;
		if (bareNameRefused(hostTargetTriple().split("-")[1])) {
			throw new Error(
				`glowcap: could not resolve an absolute path for ${file}; set GLOWCAP_LIB_DIR or populate the abi-versioned cache (a bare library name is refused on Windows and macOS, where the loader also searches the working directory)`,
			);
		}
		noteResolution(`loading bare ${file} via the OS search path`);
		return file;
	});
}
