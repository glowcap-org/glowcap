// One dialed session over a WebSocket, shared by the relay connector and the
// browser's connectors.

import { TIMEOUT } from "@glowcap/abi";
import { abortable } from "./internal/cancellation.ts";
import { GlowcapError, retainCleanupFailures } from "./errors.ts";
import type { Host } from "./host.ts";
import type { Locator } from "./locator.ts";
import { handshakeBudgetMs } from "./pump.ts";
import { Session } from "./session.ts";
import type { ConnectorRequest } from "./transport.ts";
import { openWebSocketChannel, type WebSocketByteChannel } from "./websocket.ts";

/** Dial `locator` through the WebSocket at `url`. `budgetMs` bounds the whole dial: the TCP connect, the TLS handshake,
 * the HTTP upgrade and the OCapN handshake. `null` or `0` leaves it unbounded. `verifiedChannelKey` is the partner key
 * the route itself authenticated, or `null` for a route that proves none. */
export async function dialWebSocketSession(
	host: Host,
	locator: Locator,
	request: ConnectorRequest,
	url: string,
	verifiedChannelKey: string | null,
	budgetMs: number | null = request.handshakeTimeoutMs,
): Promise<Session> {
	const started = performance.now();
	const channel = await openWithin(url, budgetMs, request.signal);
	const remainingMs = budgetMs ? Math.max(1, Math.ceil(budgetMs - (performance.now() - started))) : budgetMs;
	try {
		return await abortable(
			Session.establishDialedLocator(
				host,
				locator,
				channel,
				remainingMs,
				verifiedChannelKey,
				request,
			),
			request.signal,
			(error) => host.recordCallerlessBindingFailure("websocket.session.cancel.cleanup", error),
			(session) => session.closeTransport(),
		);
	} catch (error) {
		await retainCleanupFailures(error, [() => channel.close()]);
		throw error;
	}
}

async function openWithin(
	url: string,
	budgetMs: number | null,
	signal: AbortSignal | undefined,
): Promise<WebSocketByteChannel> {
	const limitMs = handshakeBudgetMs(budgetMs);
	if (limitMs === null) return await openWebSocketChannel(url, undefined, signal);
	const deadline = new AbortController();
	const timer = setTimeout(
		() => deadline.abort(new GlowcapError(TIMEOUT, `the server did not open the WebSocket within ${limitMs}ms`)),
		limitMs,
	);
	try {
		return await openWebSocketChannel(
			url,
			undefined,
			signal == null ? deadline.signal : AbortSignal.any([signal, deadline.signal]),
		);
	} finally {
		clearTimeout(timer);
	}
}
