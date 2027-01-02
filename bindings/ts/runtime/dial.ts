// Transport-neutral connection and handoff dialing. FFI I/O enters through
// an explicitly selected DriverProvider; an embedder that owns channel
// establishment supplies a Connector. Transport packages construct both and
// own locator interpretation.

import { thrownMessage } from "./thrown.ts";
import { checkHost, GlowcapError } from "./errors.ts";
import { Host } from "./host.ts";
import { hostS } from "./internal/ffi/host.ts";
import { L } from "./internal/layout.ts";
import { outPointer } from "./internal/seam.ts";
import { type Locator, OwnedLocator } from "./locator.ts";
import { HANDSHAKE_TIMEOUT_MS } from "./pump.ts";
import { Session } from "./session.ts";
import { NULL } from "./internal/ffi/runtime.ts";
import type { Connector, ConnectorRequest } from "./transport.ts";
import {
	BUFFER_TOO_SMALL,
	CLOSED,
	DIAL_REPORT_MEMORY_RETRY,
	INVALID_ARGUMENT,
	RouteFailure,
	routeFailureFromCause,
} from "@glowcap/abi";

const utf8Encoder = new TextEncoder();
const fallbackReason = utf8Encoder.encode("connector failed without a diagnostic");

/** Make one dial report. One refused for want of memory committed nothing, so
 * it is made again at the Host's next retry tick, until the dial is cancelled
 * or the Host is released. Returns whether the Host accepted it. */
async function submitDialReport(host: Host, signal: AbortSignal | undefined, submit: () => number): Promise<boolean> {
	while (!host.released && !signal?.aborted) {
		const result = submit();
		if (result !== DIAL_REPORT_MEMORY_RETRY) {
			checkHost(result);
			return true;
		}
		// Only a refused report needs a listener. Bound its lifetime to one
		// tick so a long shortage cannot retain every earlier race.
		if (signal == null) {
			await host.retryTick();
			continue;
		}
		if (signal.aborted) return false;
		const cancelled = Promise.withResolvers<void>();
		const cancel = () => cancelled.resolve();
		signal.addEventListener("abort", cancel, { once: true });
		try {
			await Promise.race([host.retryTick(), cancelled.promise]);
		} finally {
			signal.removeEventListener("abort", cancel);
		}
	}
	return false;
}

export async function dialWithConnector(
	connector: Connector,
	locator: Locator,
	host: Host,
	request: ConnectorRequest,
): Promise<Session> {
	if (!connector.supports(locator.transport)) {
		throw new GlowcapError(
			INVALID_ARGUMENT,
			`connector does not advertise transport ${JSON.stringify(locator.transport)}`,
		);
	}
	if (host.driverLoop != null) {
		throw new GlowcapError(
			INVALID_ARGUMENT,
			"a driver-loop Host cannot open an embedder-owned byte channel",
		);
	}
	return await connector.connect(host, locator, request);
}

export async function dialExporter(
	locator: Locator,
	host: Host,
	pendingDial: NonNullable<ConnectorRequest["pendingDial"]>,
	signal?: AbortSignal,
	introducer: Session | null = null,
): Promise<Session> {
	if (host.driverLoop != null) {
		throw new GlowcapError(
			INVALID_ARGUMENT,
			"driver-loop handoff dials are owned by the driver",
		);
	}
	const connector = host.connectorFor(locator.transport);
	if (connector == null) {
		throw GlowcapError.transportUnavailable(
			`UnknownTransport: byte-fed Host has no connector for transport ${JSON.stringify(locator.transport)}`,
		);
	}
	return await dialWithConnector(connector, locator, host, {
		introducer,
		redeem: true,
		pendingDial,
		handshakeTimeoutMs: HANDSHAKE_TIMEOUT_MS,
		signal,
	});
}

/** Copy out the locator a borrowed view describes. */
function locatorAt(view: Uint8Array<ArrayBuffer>): Locator {
	const owned = OwnedLocator.cloneView(view);
	try {
		return owned.value();
	} finally {
		owned.release();
	}
}

/** Execute one byte-fed Host DIAL action and report its terminal result. */
export async function runDialTicket(
	host: Host,
	ticket: bigint,
	routeIndex: bigint,
	signal?: AbortSignal,
): Promise<void> {
	let session: Session | null = null;
	try {
		if (host.released || signal?.aborted) return;
		const view = new Uint8Array(L.LOCATOR_VIEW_SIZE);
		const count = new Uint8Array(L.ptrSize);
		let hints: Uint8Array | null = null;
		let rc = hostS.glowcap_host_pending_dial(
			host.raw,
			ticket,
			routeIndex,
			null,
			0n,
			view,
			count,
		);
		if (rc === BUFFER_TOO_SMALL) {
			const capacity = Number(L.getUsize(new DataView(count.buffer), 0));
			hints = new Uint8Array(L.LOCATOR_HINT_VIEW_SIZE * capacity);
			rc = hostS.glowcap_host_pending_dial(
				host.raw,
				ticket,
				routeIndex,
				hints,
				BigInt(capacity),
				view,
				count,
			);
		}
		checkHost(rc);
		const locator = locatorAt(view);
		const source = new Uint8Array(L.ptrSize);
		checkHost(hostS.glowcap_host_pending_dial_introducer(host.raw, ticket, routeIndex, source));
		const sourcePtr = outPointer(source);
		const introducer = sourcePtr === NULL ? null : host.getSession(sourcePtr) ?? null;
		session = await dialExporter(locator, host, { ticket, routeIndex }, signal, introducer);
		const adopted = new Uint8Array(1);
		const established = session;
		const committed = await submitDialReport(host, signal, () => {
			const raw = established.raw;
			if (raw === NULL) throw new GlowcapError(CLOSED, "the session has been released");
			return hostS.glowcap_host_dialed(host.raw, ticket, routeIndex, raw, adopted);
		});
		if (!committed || adopted[0] === 0) {
			await session.closeTransport();
			return;
		}
		// A reported dial retires close-relevant pending work; wake any parked
		// close driver.
		host.signalCloseActivity();
		// No caller holds this session, so its failure is the DIAL action's.
		void session.serve().catch((error) => host.recordCallerlessBindingFailure("host.action", error));
		session = null;
	} catch (error) {
		if (session != null) {
			try {
				await session.closeTransport();
			} catch (cleanup) {
				host.recordCallerlessBindingFailure("host.action", cleanup);
			}
		}
		if (host.released || signal?.aborted) return;
		let cause = RouteFailure.PeerUnreachable;
		let reason = fallbackReason;
		try {
			const typed = GlowcapError.is(error);
			if (typed) cause = routeFailureFromCause(error.breakCause) ?? cause;
			const diagnostic = typed && cause === RouteFailure.TransportUnavailable
				? `glowcap error ${error.code}: ${error.detail ?? ""}`
				: thrownMessage(error);
			reason = utf8Encoder.encode(diagnostic);
		} catch {
			// A connector's rejection can also refuse conversion to text.
		}
		await submitDialReport(
			host,
			signal,
			() => hostS.glowcap_host_dial_failed(host.raw, ticket, routeIndex, cause, reason, BigInt(reason.length)),
		);
		host.signalCloseActivity();
	}
}
