/// <reference lib="dom" />

import {
	WEBRTC_DATA_CHANNEL_QUEUE_BYTES,
	WEBRTC_MAX_ICE_CANDIDATE_BYTES,
	WEBRTC_MAX_SIGNAL_BYTES,
	WEBRTC_PENDING_ICE_CANDIDATE_QUEUE_BYTES,
} from "@glowcap/abi";
import { acceptRemoteCandidate } from "../exchange.ts";
import { RtcPeer } from "../peer.ts";
import { assertDeepEquals } from "../../test/assert.ts";
import { fakeChannel, installFakePeerConnection } from "./fake_peer_connection.ts";

async function rejectionOf(promise: Promise<unknown>): Promise<unknown> {
	try {
		await promise;
	} catch (error) {
		return error;
	}
	throw new Error("expected promise to reject");
}

Deno.test("RtcPeer gives the browser the embedding's ICE configuration", () => {
	const fake = installFakePeerConnection(() => Promise.resolve());
	try {
		const iceServers = [{
			urls: ["turn:turn.example:3478?transport=udp", "turns:turn.example:5349?transport=tcp"],
			username: "short-lived-user",
			credential: "short-lived-secret",
		}];
		const peer = new RtcPeer({ offerer: false, iceServers });
		assertDeepEquals(fake.instance().configuration, { iceServers });
		peer.close();
	} finally {
		fake.restore();
	}
});

Deno.test("RtcPeer refuses an array candidate without sending it to the browser", async () => {
	const fake = installFakePeerConnection(() => Promise.resolve());
	const peer = new RtcPeer({ offerer: false });
	try {
		const remote = peer.setRemoteOffer("offer");
		fake.instance().finishRemoteDescription();
		await remote;
		const error = await rejectionOf(peer.addRemoteCandidate([]));
		if (!(error instanceof TypeError)) throw error;
		assertDeepEquals(fake.instance().calls, ["set remote"]);
	} finally {
		peer.close();
		fake.restore();
	}
});

Deno.test("RtcPeer applies pre-SDP ICE candidates in arrival order", async () => {
	const fake = installFakePeerConnection(() => Promise.resolve());
	try {
		const peer = new RtcPeer({ offerer: false });
		const first = peer.addRemoteCandidate({ candidate: "first" });
		const second = peer.addRemoteCandidate({ candidate: "second" });
		const setRemote = peer.setRemoteOffer("offer");
		const pc = fake.instance();
		assertDeepEquals(pc.calls, ["set remote"]);
		pc.finishRemoteDescription();
		await Promise.all([setRemote, first, second]);
		assertDeepEquals(pc.calls, ["set remote", "candidate first", "candidate second"]);
	} finally {
		fake.restore();
	}
});

Deno.test("RtcPeer snapshots a candidate retained before remote SDP", async () => {
	const fake = installFakePeerConnection(() => Promise.resolve());
	try {
		const peer = new RtcPeer({ offerer: false });
		const candidate = { candidate: "original", sdpMid: "0" };
		const applied = peer.addRemoteCandidate(candidate);
		candidate.candidate = "mutated";
		const setRemote = peer.setRemoteOffer("offer");
		const pc = fake.instance();
		pc.finishRemoteDescription();
		await Promise.all([setRemote, applied]);
		assertDeepEquals(pc.calls, ["set remote", "candidate original"]);
	} finally {
		fake.restore();
	}
});

Deno.test("RtcPeer surfaces a queued ICE failure without stranding later candidates", async () => {
	const failure = new Error("candidate refused");
	const fake = installFakePeerConnection((candidate) =>
		candidate.candidate === "bad" ? Promise.reject(failure) : Promise.resolve()
	);
	try {
		const peer = new RtcPeer({ offerer: false });
		const bad = peer.addRemoteCandidate({ candidate: "bad" });
		const good = peer.addRemoteCandidate({ candidate: "good" });
		const setRemote = peer.setRemoteOffer("offer");
		const pc = fake.instance();
		pc.finishRemoteDescription();
		const [setError, badError] = await Promise.all([
			rejectionOf(setRemote),
			rejectionOf(bad),
			good,
		]);
		assertDeepEquals(setError, failure);
		assertDeepEquals(badError, failure);
		assertDeepEquals(pc.calls, ["set remote", "candidate bad", "candidate good"]);
	} finally {
		fake.restore();
	}
});

Deno.test("RtcPeer bounds the installed remote-candidate chain", async () => {
	const held = Promise.withResolvers<void>();
	const fake = installFakePeerConnection(async () => await held.promise);
	try {
		const peer = new RtcPeer({ offerer: false });
		const setRemote = peer.setRemoteOffer("offer");
		fake.instance().finishRemoteDescription();
		await setRemote;
		const admitted = Array.from(
			{ length: 256 },
			(_, index) => peer.addRemoteCandidate({ candidate: `candidate-${index}` }),
		);
		const error = await rejectionOf(
			peer.addRemoteCandidate({ candidate: "candidate-overflow" }),
		);
		if (!String(error).includes("too many pending ICE candidates")) throw error;
		held.resolve();
		await Promise.all(admitted);
	} finally {
		fake.restore();
	}
});

Deno.test("closing RtcPeer stops queued candidates before they reach RTCPeerConnection", async () => {
	const entered = Promise.withResolvers<void>();
	const held = Promise.withResolvers<void>();
	const fake = installFakePeerConnection(() => {
		entered.resolve();
		return held.promise;
	});
	try {
		const peer = new RtcPeer({ offerer: false });
		const installed = peer.setRemoteOffer("offer");
		const connection = fake.instance();
		connection.finishRemoteDescription();
		await installed;
		const first = peer.addRemoteCandidate({ candidate: "first" });
		await entered.promise;
		const second = rejectionOf(peer.addRemoteCandidate({ candidate: "second" }));
		const reason = new Error("the exchange was cancelled");
		peer.close(reason);
		held.resolve();
		await first;
		if (await second !== reason) throw new Error("queued ICE did not receive the peer's close reason");
		assertDeepEquals(connection.calls, ["set remote", "candidate first", "close"]);
	} finally {
		fake.restore();
	}
});

Deno.test("late browser events leave a closed peer sealed", async () => {
	const fake = installFakePeerConnection(() => Promise.resolve());
	try {
		const peer = new RtcPeer({ offerer: false });
		const connection = fake.instance();
		const remote = rejectionOf(peer.setRemoteOffer("offer"));
		const local = rejectionOf(peer.createAnswer());
		const reason = new Error("peer closed");
		peer.close(reason);
		const browserError = new Error("remote description did not install");
		connection.failRemoteDescription(browserError);
		assertDeepEquals(await remote, browserError);
		assertDeepEquals(await local, reason);

		const signaled: RTCIceCandidateInit[] = [];
		peer.onLocalCandidate((candidate) => signaled.push(candidate));
		connection.emitLocalCandidate("late candidate");
		const channel = fakeChannel();
		let closed = false;
		channel.close = () => {
			closed = true;
		};
		connection.emitDataChannel(channel);
		assertDeepEquals({ signaled, closed }, { signaled: [], closed: true });
		assertDeepEquals(await rejectionOf(peer.addRemoteCandidate({ candidate: "late" })), reason);
		assertDeepEquals(connection.calls, ["set remote", "create answer", "close"]);
	} finally {
		fake.restore();
	}
});

Deno.test("RtcPeer refuses oversized remote-candidate text before retaining it", async () => {
	const fake = installFakePeerConnection(() => Promise.resolve());
	try {
		const peer = new RtcPeer({ offerer: false });
		const error = await rejectionOf(
			peer.addRemoteCandidate({ candidate: "x".repeat(WEBRTC_MAX_ICE_CANDIDATE_BYTES + 1) }),
		);
		if (!String(error).includes("ICE candidate is too large")) throw error;
		peer.close();
	} finally {
		fake.restore();
	}
});

Deno.test("RtcPeer measures remote-candidate text in UTF-8 bytes", async () => {
	const fake = installFakePeerConnection(() => Promise.resolve());
	try {
		const peer = new RtcPeer({ offerer: false });
		const tooManyBytes = "é".repeat(Math.floor(WEBRTC_MAX_ICE_CANDIDATE_BYTES / 2) + 1);
		const error = await rejectionOf(
			peer.addRemoteCandidate({ candidate: tooManyBytes }),
		);
		if (!String(error).includes("ICE candidate is too large")) throw error;
		peer.close();
	} finally {
		fake.restore();
	}
});

Deno.test("RtcPeer bounds pending remote-candidate bytes", async () => {
	const held = Promise.withResolvers<void>();
	const fake = installFakePeerConnection(async () => await held.promise);
	try {
		const peer = new RtcPeer({ offerer: false });
		const setRemote = peer.setRemoteOffer("offer");
		fake.instance().finishRemoteDescription();
		await setRemote;
		const maxCandidateBytes = "é".repeat(WEBRTC_MAX_ICE_CANDIDATE_BYTES / 2);
		const admittedCount = Math.floor(
			WEBRTC_PENDING_ICE_CANDIDATE_QUEUE_BYTES / WEBRTC_MAX_ICE_CANDIDATE_BYTES,
		);
		const admitted = Array.from(
			{ length: admittedCount },
			() => peer.addRemoteCandidate({ candidate: maxCandidateBytes }),
		);
		const error = await rejectionOf(
			peer.addRemoteCandidate({ candidate: maxCandidateBytes }),
		);
		if (!String(error).includes("too many pending ICE candidates")) throw error;
		held.resolve();
		await Promise.all(admitted);
	} finally {
		fake.restore();
	}
});

Deno.test("RtcPeer rejects oversized remote SDP before browser parsing", async () => {
	const fake = installFakePeerConnection(() => Promise.resolve());
	try {
		const peer = new RtcPeer({ offerer: false });
		const error = await rejectionOf(
			Promise.resolve().then(() => peer.setRemoteOffer("x".repeat(WEBRTC_MAX_SIGNAL_BYTES + 1))),
		);
		if (!String(error).includes("SDP is too large")) throw error;
		assertDeepEquals(fake.instance().calls, []);
		peer.close();
	} finally {
		fake.restore();
	}
});

Deno.test("RtcPeer rejects oversized generated offer before browser commit", async () => {
	const fake = installFakePeerConnection(() => Promise.resolve(), {
		offerSdp: "x".repeat(WEBRTC_MAX_SIGNAL_BYTES + 1),
	});
	try {
		const peer = new RtcPeer({ offerer: true });
		const error = await rejectionOf(peer.createOffer());
		if (!String(error).includes("SDP is too large")) throw error;
		assertDeepEquals(fake.instance().calls, ["create offer"]);
		peer.close();
	} finally {
		fake.restore();
	}
});

Deno.test("RtcPeer rejects oversized generated answer before browser commit", async () => {
	const fake = installFakePeerConnection(() => Promise.resolve(), {
		answerSdp: "x".repeat(WEBRTC_MAX_SIGNAL_BYTES + 1),
	});
	try {
		const peer = new RtcPeer({ offerer: false });
		const error = await rejectionOf(peer.createAnswer());
		if (!String(error).includes("SDP is too large")) throw error;
		assertDeepEquals(fake.instance().calls, ["create answer"]);
		peer.close();
	} finally {
		fake.restore();
	}
});

Deno.test("RtcPeer measures remote SDP in UTF-8 bytes", async () => {
	const fake = installFakePeerConnection(() => Promise.resolve());
	try {
		const peer = new RtcPeer({ offerer: false });
		const tooManyBytes = "é".repeat(Math.floor(WEBRTC_MAX_SIGNAL_BYTES / 2) + 1);
		const error = await rejectionOf(Promise.resolve().then(() => peer.setRemoteOffer(tooManyBytes)));
		if (!String(error).includes("SDP is too large")) throw error;
		assertDeepEquals(fake.instance().calls, []);
		peer.close();
	} finally {
		fake.restore();
	}
});

Deno.test("acceptRemoteCandidate rejects oversized JSON before parsing", async () => {
	let called = false;
	const peer = {
		addRemoteCandidate(): Promise<void> {
			called = true;
			return Promise.resolve();
		},
	};
	const error = await rejectionOf(
		acceptRemoteCandidate(peer, "x".repeat(WEBRTC_MAX_SIGNAL_BYTES + 1)),
	);
	if (!String(error).includes("signaling message is too large")) throw error;
	assertDeepEquals(called, false);
});

Deno.test("acceptRemoteCandidate measures JSON in UTF-8 bytes before parsing", async () => {
	let called = false;
	const peer = {
		addRemoteCandidate(): Promise<void> {
			called = true;
			return Promise.resolve();
		},
	};
	const tooManyBytes = "é".repeat(Math.floor(WEBRTC_MAX_SIGNAL_BYTES / 2) + 1);
	const error = await rejectionOf(acceptRemoteCandidate(peer, tooManyBytes));
	if (!String(error).includes("signaling message is too large")) throw error;
	assertDeepEquals(called, false);
});

Deno.test("RtcPeer close rejects a channel-open wait", async () => {
	const fake = installFakePeerConnection(() => Promise.resolve());
	try {
		const peer = new RtcPeer({ offerer: false });
		const opening = peer.waitOpen();
		peer.close();
		const error = await rejectionOf(opening);
		if (!String(error).includes("peer closed")) throw error;
	} finally {
		fake.restore();
	}
});

Deno.test("RtcPeer closes its connection when the session closes its channel", async () => {
	const fake = installFakePeerConnection(() => Promise.resolve());
	try {
		const peer = new RtcPeer({ offerer: false });
		fake.instance().emitDataChannel(fakeChannel({ readyState: "open" }));
		await peer.waitOpen();
		peer.channel().close();
		assertDeepEquals(fake.instance().calls.filter((call) => call === "close"), ["close"]);
		peer.close();
		assertDeepEquals(fake.instance().calls.filter((call) => call === "close"), ["close"]);
	} finally {
		fake.restore();
	}
});

Deno.test("RtcPeer close finishes adapter I/O without a browser close event", async () => {
	const fake = installFakePeerConnection(() => Promise.resolve());
	try {
		const peer = new RtcPeer({ offerer: false });
		const connection = fake.instance();
		const dc = fakeChannel({ readyState: "open" });
		Object.defineProperty(dc, "bufferedAmount", { value: WEBRTC_DATA_CHANNEL_QUEUE_BYTES + 1 });
		let watchingDrain = false;
		dc.addEventListener = (type: string) => {
			if (type === "bufferedamountlow") watchingDrain = true;
		};
		dc.removeEventListener = (type: string) => {
			if (type === "bufferedamountlow") watchingDrain = false;
		};
		dc.send = () => {};
		dc.close = () => {
			connection.calls.push("close channel");
		};
		connection.emitDataChannel(dc);
		await peer.waitOpen();
		const channel = peer.channel();
		let readResult: Uint8Array | null | undefined;
		let writeResult: string | undefined;
		void channel.read().then((value) => {
			readResult = value;
		});
		void channel.write(Uint8Array.of(1)).then(
			() => {
				writeResult = "written";
			},
			(error) => {
				writeResult = String(error);
			},
		);
		await Promise.resolve();
		assertDeepEquals({ watchingDrain, readResult, writeResult }, {
			watchingDrain: true,
			readResult: undefined,
			writeResult: undefined,
		});

		peer.close();
		await new Promise<void>((resolve) => setTimeout(resolve, 0));
		assertDeepEquals(connection.calls, ["close channel", "close"]);
		assertDeepEquals(watchingDrain, false);
		assertDeepEquals(readResult, null);
		assertDeepEquals(writeResult, "Error: webrtc: data channel closed");
	} finally {
		fake.restore();
	}
});

Deno.test("RtcPeer refuses unreliable data channels", async () => {
	const fake = installFakePeerConnection(() => Promise.resolve());
	try {
		const peer = new RtcPeer({ offerer: false });
		const opening = peer.waitOpen();
		fake.instance().emitDataChannel(fakeChannel({ maxRetransmits: 0 }));
		const error = await rejectionOf(opening);
		if (!String(error).includes("reliable ordered ocapn")) throw error;
	} finally {
		fake.restore();
	}
});

Deno.test("RtcPeer turns the ICE agent's terminal failure into a rejected open", async () => {
	const fake = installFakePeerConnection(() => Promise.resolve());
	try {
		const peer = new RtcPeer({ offerer: false });
		const opening = peer.waitOpen();
		// Two peers with no route to each other never open a data channel and
		// never fail one either; the connection state is the only verdict. It
		// must settle the open with a reason a person can act on, not hang.
		fake.instance().failConnection();
		const error = await rejectionOf(opening);
		if (!String(error).includes("ICE failed")) throw error;
		peer.close();
	} finally {
		fake.restore();
	}
});

Deno.test("RtcPeer gives a lost connection to the channel's reader behind its unread packets", async () => {
	const fake = installFakePeerConnection(() => Promise.resolve());
	try {
		const peer = new RtcPeer({ offerer: false });
		const dc = fakeChannel({ readyState: "open" });
		fake.instance().emitDataChannel(dc);
		await peer.waitOpen();
		const channel = peer.channel();
		dc.onmessage?.(new MessageEvent("message", { data: Uint8Array.of(1).buffer }));
		dc.onmessage?.(new MessageEvent("message", { data: Uint8Array.of(2).buffer }));
		// The partner stopped answering. What it sent first is still read, and
		// then the reader learns the connection was lost, not that the stream ended.
		fake.instance().failConnection();
		assertDeepEquals([await channel.read(), await channel.read()], [Uint8Array.of(1), Uint8Array.of(2)]);
		const error = await rejectionOf(channel.read());
		if (!String(error).includes("connection to the peer was lost")) throw error;
		const refused = await rejectionOf(channel.write(Uint8Array.of(3)));
		if (!String(refused).includes("connection to the peer was lost")) throw refused;
	} finally {
		fake.restore();
	}
});
