import * as tcp from "@glowcap/tcp";
import { CLOSED, DESIGNATOR_SCHEME_ADDRESS, TIMEOUT } from "@glowcap/abi";
import { connectTcp, listenLoopback } from "../tcp.ts";
import {
	bareLocator,
	GlowcapError,
	HANDSHAKE_TIMEOUT_MS,
	Host,
	Ref,
	Runtime,
	Session,
	Sym,
} from "../../runtime/mod.ts";
import { assert, ok, within } from "./support.ts";

/** Prove cancel observation, finish settlement, and finite-grace escalation. */
export async function runFinishClosePolicy(): Promise<void> {
	// A loop-backed client's cancel must own both the progress refusal and the
	// native vow rejection, including a pipeline behind a still-pending call.
	for (const profile of ["interop", "glowcap"] as const) {
		await using serverHost = new Host(undefined, { profile });
		await using server = await tcp.listen("127.0.0.1", 0, { host: serverHost });
		await using runtime = await Runtime.open({ profile, providers: [tcp.provider({ profiles: [tcp.plain] })] });
		let entered!: () => void;
		const callEntered = new Promise<void>((resolve) => entered = resolve);
		let releaseAnswer!: (value: null) => void;
		const answer = new Promise<null>((resolve) => releaseAnswer = resolve);
		let returned: Ref | undefined;
		serverHost.publish("pending", (verb, args) => {
			if (verb === "accept") {
				assert(args[0] instanceof Ref, "pending argument lifted to a capability");
				returned = args[0];
				return undefined;
			}
			entered();
			return answer;
		});
		const accepting = server[Symbol.asyncIterator]().next();
		const client = await runtime.connect(tcp.locator("127.0.0.1", server.port));
		const incoming = await accepting;
		assert(!incoming.done, "cancel proof accepted its partner");
		const serving = Promise.allSettled([incoming.value.serve()]);
		try {
			const service = await client.fetch("pending");
			const pending = client.send(service, "open");
			await within(callEntered, 2_000, "the pending call reaching its partner");
			await client.send(service, "accept", [pending]);
			assert(returned instanceof Ref, "partner retained the unresolved capability");
			let received: Ref | undefined;
			client.publish("callback", (_verb, args) => {
				assert(args[0] instanceof Ref, "returned pending capability lifted");
				received = args[0];
			});
			// Send the same unresolved answer back through an ordinary callback.
			const callback = await incoming.value.fetch("callback");
			await incoming.value.send(callback, "push", [returned]);
			assert(received instanceof Ref, "original client retained the returned capability");
			const pipeline = client.send(pending, "read");
			const observed = Promise.allSettled([pending, pending.then((value) => value), pipeline]);
			await within(client.close({ pending: "cancel" }), 5_000, "cancel with active observations");
			const [first, repeated, dependent] = await within(observed, 2_000, "cancelled vow observations");
			for (const outcome of [first, repeated, dependent]) {
				assert(
					outcome.status === "rejected" && outcome.reason instanceof GlowcapError &&
						outcome.reason.code === CLOSED,
					"cancelled observation retained its typed CLOSED failure",
				);
			}
			assert(
				first.status === "rejected" && repeated.status === "rejected" && first.reason === repeated.reason,
				"repeated observation retained the same failure object",
			);
			// The partner must observe clean EOF while its answer is still pending.
			const [outcome] = await within(serving, 5_000, "the partner session observing the cancelled close");
			if (outcome.status === "rejected") throw outcome.reason;
		} finally {
			releaseAnswer(null);
		}
		ok(`${profile} cancel close owns original, repeated, and pipelined vow observations`);
	}

	// Work admitted before the close barrier may settle within its grace. Repeated
	// close calls observe the one barrier rather than starting parallel teardown.
	{
		const listener = await listenLoopback();
		const designator = tcp.addressDesignator("127.0.0.1", listener.port);
		await using serverHost = new Host();
		const host = new Host();
		let enteredCall!: () => void;
		const callEntered = new Promise<void>((resolve) => enteredCall = resolve);
		let releaseAnswer!: () => void;
		const answerGate = new Promise<void>((resolve) => releaseAnswer = resolve);
		serverHost.publish("svc", () => {
			enteredCall();
			return answerGate.then(() => new Sym("done"));
		});
		const accepting = (async () =>
			Session.establishAccepted(serverHost, {
				transport: "tcp",
				designatorScheme: DESIGNATOR_SCHEME_ADDRESS,
				serverDesignator: designator,
				channel: await listener.accept(),
				verifiedChannelKey: null,
			}, HANDSHAKE_TIMEOUT_MS))();
		const dialing = Session.establishDialedLocator(
			host,
			bareLocator("tcp", designator),
			await connectTcp("127.0.0.1", listener.port),
			HANDSHAKE_TIMEOUT_MS,
			null,
		);
		const [serverSession, session] = await Promise.all([accepting, dialing]);
		const servingServer = serverSession.serve().catch(() => {});
		const servingClient = session.serve().catch(() => {});
		const service = await session.fetch("svc");
		const reply = session.send(service, "work", []);
		await within(callEntered, 2_000, "the admitted call reaching the partner");
		const first = host.close({ pending: "finish", graceMs: 5_000 });
		const second = host.close({ pending: "finish", graceMs: 5_000 });
		assert(first === second, "repeated close returns the one shared close barrier");
		releaseAnswer();
		const settled = await within(reply, 5_000, "the admitted vow settling under finish close");
		assert(settled instanceof Sym && settled.value === "done", "finish close let the admitted vow settle");
		await within(first, 5_000, "finish close settlement");
		listener.close();
		await serverHost.close();
		await Promise.all([servingServer, servingClient]);
		ok("a finish close settles admitted work and repeated close shares its barrier");
	}

	// A negotiating byte-fed session that cannot settle spends its grace,
	// escalates to cancel, reaches release, and records the typed timeout.
	{
		const listener = await listenLoopback();
		const designator = tcp.addressDesignator("127.0.0.1", listener.port);
		const host = new Host();
		const silent = listener.accept();
		const connection = await connectTcp("127.0.0.1", listener.port);
		const negotiating = Session.establishDialedLocator(
			host,
			bareLocator("tcp", designator),
			connection,
			HANDSHAKE_TIMEOUT_MS,
			null,
		).catch(() => null);
		let timedOut: GlowcapError | null = null;
		try {
			await within(host.close({ pending: "finish", graceMs: 20 }), 5_000, "finite-grace finish close");
		} catch (error) {
			if (error instanceof GlowcapError) timedOut = error;
		}
		assert(timedOut?.code === TIMEOUT, "a spent finish grace surfaces the typed timeout");
		let repeated: GlowcapError | null = null;
		try {
			await host.close();
		} catch (error) {
			if (error instanceof GlowcapError) repeated = error;
		}
		assert(repeated?.code === TIMEOUT, "close after the barrier observes the recorded timeout");
		connection.close();
		(await silent).close();
		await negotiating;
		listener.close();
		ok("a finish close that outlives its finite grace reports the typed TIMEOUT");
	}

	// The loop-backed twin must wake its parked driver step at the same deadline
	// and report the same typed outcome.
	{
		const listener = await listenLoopback();
		const runtime = await Runtime.open({ providers: [tcp.provider({ profiles: [tcp.plain] })] });
		const silent = listener.accept();
		const negotiating = runtime.connect(tcp.locator("127.0.0.1", listener.port)).catch(() => null);
		let timedOut: GlowcapError | null = null;
		try {
			await within(runtime.close({ pending: "finish", graceMs: 20 }), 5_000, "loop finite-grace finish close");
		} catch (error) {
			if (error instanceof GlowcapError) timedOut = error;
		}
		assert(timedOut?.code === TIMEOUT, "a spent loop finish grace surfaces the typed timeout");
		(await silent).close();
		await negotiating;
		listener.close();
		ok("a loop finish close that outlives its finite grace reports the typed TIMEOUT");
	}
	// A finish that spends its grace is one failure, whichever tier drives the
	// session: serve and close both report it.
	{
		const host = new Host();
		host.publish("ask", () => new Promise<null>(() => {}));
		const server = await tcp.listen("127.0.0.1", 0, { host });
		const runtime = await Runtime.open({ providers: [tcp.provider({ profiles: [tcp.plain] })] });
		const accepting = server[Symbol.asyncIterator]().next();
		const session = await runtime.connect(tcp.locator("127.0.0.1", server.port));
		const incoming = await accepting;
		assert(!incoming.done, "the finish proof accepted its partner");
		const partner = Promise.allSettled([incoming.value.serve()]);
		const serving = Promise.allSettled([session.serve()]);
		const asked = Promise.allSettled([session.send(await session.fetch("ask"), "ask", [])]);
		const closing = Promise.allSettled([session.close({ pending: "finish", graceMs: 20 })]);
		const [[served], [closed]] = await within(Promise.all([serving, closing]), 5_000, "loop finish close");
		assert(closed.status === "rejected" && closed.reason.code === TIMEOUT, "the loop close hid its spent grace");
		assert(served.status === "rejected" && served.reason === closed.reason, "the loop serve hid the spent grace");
		await within(asked, 2_000, "the call the finish gave up on");
		await runtime.close();
		await within(partner, 5_000, "the partner of the finished session");
		await server.close();
		await host.close();
		ok("a loop session's serve and close report one spent grace");
	}
}
