// Independent test vectors for the sealed channel's Noise handshake.
//
// Caller: `zig build noise-vectors-check` runs this with `--check`. A person
// regenerating the committed vector runs it with `--write`.
//
// Effect: builds the handshake transcript from the Noise specification and
// one hybrid identity proof from ADR-0082, with libraries that share no code
// with glowcap's Zig implementation, and holds the committed vector files to
// them. Every run first reproduces a
// known ML-KEM-1024 answer and the published cacophony `Noise_XK` vector, so
// this tool's own primitives and Noise core answer to an outside authority
// before its output is trusted.
//
// Inputs: `--check` or `--write`. Paths resolve from this file's location.
// Output: one line on success. Exit 1 with the first differing field on any
// mismatch, exit 2 on a usage error.

import { chacha20poly1305 } from "@noble/ciphers/chacha.js";
import { ed25519, x25519 } from "@noble/curves/ed25519.js";
import { blake2s } from "@noble/hashes/blake2.js";
import { blake3 } from "@noble/hashes/blake3.js";
import { hmac } from "@noble/hashes/hmac.js";
import { ml_dsa87 } from "@noble/post-quantum/ml-dsa.js";
import { ml_kem1024 } from "@noble/post-quantum/ml-kem.js";

const xkName = "Noise_XK_25519_ChaChaPoly_BLAKE2s";
const hybridName = "Noise_XKhfs_25519+MLKEM1024_ChaChaPoly_BLAKE2s";
const kemPublicBytes = 1568;
const vectorDir = new URL("../../test/foundation/noise_vectors/", import.meta.url);
const publishedUrl = new URL("cacophony_xk_25519_chachapoly_blake2s.json", vectorDir);
const hybridUrl = new URL("xkhfs_25519_mlkem1024_chachapoly_blake2s.json", vectorDir);
const proofUrl = new URL("sealed_identity_proof.json", vectorDir);

/**
 * `transcript` is the handshake hash after the message's tokens and before
 * its payload, which is what an identity proof in that payload signs. Only
 * the hybrid vector's handshake messages carry it.
 */
type Message = { payload: string; ciphertext: string; transcript?: string };

/** The fields of a cacophony vector that this handshake uses. */
type Inputs = {
	init_prologue: string;
	init_static: string;
	init_ephemeral: string;
	init_remote_static: string;
	resp_prologue: string;
	resp_static: string;
	resp_ephemeral: string;
};

type Published = Inputs & { protocol_name: string; handshake_hash: string; messages: Message[] };

type HybridVector = Published & {
	init_kem_seed: string;
	resp_kem_seed: string;
	noncanonical_message_one: string;
};

class Mismatch extends Error {}

function hex(bytes: Uint8Array): string {
	return Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

function unhex(text: string): Uint8Array {
	if (text.length % 2 !== 0 || /[^0-9a-f]/.test(text)) throw new Mismatch(`not lowercase hex: ${text.slice(0, 16)}`);
	const out = new Uint8Array(text.length / 2);
	for (let i = 0; i < out.length; i += 1) out[i] = parseInt(text.slice(i * 2, i * 2 + 2), 16);
	return out;
}

function concat(...parts: Uint8Array[]): Uint8Array {
	const out = new Uint8Array(parts.reduce((total, part) => total + part.length, 0));
	let at = 0;
	for (const part of parts) {
		out.set(part, at);
		at += part.length;
	}
	return out;
}

function counting(start: number, length: number): Uint8Array {
	return Uint8Array.from({ length }, (_, i) => start + i);
}

function expectEqual(name: string, actual: string, expected: string): void {
	if (actual !== expected) {
		throw new Mismatch(`${name}: expected ${expected.slice(0, 64)}, built ${actual.slice(0, 64)}`);
	}
}

/** The Noise specification's SymmetricState with its CipherState folded in. */
class SymmetricState {
	ck: Uint8Array;
	h: Uint8Array;
	k: Uint8Array | null = null;
	n = 0n;

	constructor(protocolName: string) {
		const name = new TextEncoder().encode(protocolName);
		// Both suite names are longer than one digest, so the specification hashes them.
		if (name.length <= 32) throw new Mismatch("protocol name unexpectedly fits one digest");
		this.h = blake2s(name);
		this.ck = this.h;
	}

	mixHash(data: Uint8Array): void {
		this.h = blake2s(concat(this.h, data));
	}

	mixKey(inputKeyMaterial: Uint8Array): void {
		const [ck, k] = hkdf2(this.ck, inputKeyMaterial);
		this.ck = ck;
		this.k = k;
		this.n = 0n;
	}

	encryptAndHash(plaintext: Uint8Array): Uint8Array {
		const sealed = this.k == null ? plaintext : seal(this.k, this.n++, this.h, plaintext);
		this.mixHash(sealed);
		return sealed;
	}

	decryptAndHash(sealed: Uint8Array): Uint8Array {
		const plaintext = this.k == null ? sealed : open(this.k, this.n++, this.h, sealed);
		this.mixHash(sealed);
		return plaintext;
	}

	split(): [Uint8Array, Uint8Array] {
		return hkdf2(this.ck, new Uint8Array(0));
	}
}

/** The specification's HKDF with two outputs. */
function hkdf2(chainingKey: Uint8Array, inputKeyMaterial: Uint8Array): [Uint8Array, Uint8Array] {
	const temp = hmac(blake2s, chainingKey, inputKeyMaterial);
	const first = hmac(blake2s, temp, Uint8Array.of(1));
	const second = hmac(blake2s, temp, concat(first, Uint8Array.of(2)));
	return [first, second];
}

/** Four zero bytes, then the counter as eight little-endian bytes. */
function nonce(n: bigint): Uint8Array {
	const out = new Uint8Array(12);
	new DataView(out.buffer).setBigUint64(4, n, true);
	return out;
}

function seal(key: Uint8Array, n: bigint, ad: Uint8Array, plaintext: Uint8Array): Uint8Array {
	return chacha20poly1305(key, nonce(n), ad).encrypt(plaintext);
}

function open(key: Uint8Array, n: bigint, ad: Uint8Array, sealed: Uint8Array): Uint8Array {
	return chacha20poly1305(key, nonce(n), ad).decrypt(sealed);
}

type Hybrid = {
	initKemSeed: Uint8Array;
	respKemSeed: Uint8Array;
	/** Sent in place of the dialer's ML-KEM public key when set. */
	forcedKemPublic?: Uint8Array;
};

type Transcript = { messages: Uint8Array[]; payloadTranscripts: Uint8Array[]; handshakeHash: Uint8Array };

/**
 * Run one handshake and its transport messages, both sides, checking that
 * each side reads what the other wrote. `hybrid` adds the `e1` and `ekem1`
 * tokens of the hybrid forward secrecy extension.
 */
function transcript(name: string, inputs: Inputs, payloads: Uint8Array[], hybrid: Hybrid | null): Transcript {
	const prologue = unhex(inputs.init_prologue);
	const initStatic = unhex(inputs.init_static);
	const initEphemeral = unhex(inputs.init_ephemeral);
	const respStatic = unhex(inputs.resp_static);
	const respEphemeral = unhex(inputs.resp_ephemeral);
	const respStaticPublic = x25519.getPublicKey(respStatic);
	expectEqual("init_remote_static", hex(respStaticPublic), inputs.init_remote_static);
	expectEqual("resp_prologue", inputs.resp_prologue, inputs.init_prologue);

	const dialer = new SymmetricState(name);
	const answerer = new SymmetricState(name);
	for (const side of [dialer, answerer]) {
		side.mixHash(prologue);
		// XK pre-message: the answerer's static.
		side.mixHash(respStaticPublic);
	}
	const messages: Uint8Array[] = [];
	const payloadTranscripts: Uint8Array[] = [];

	// -> e, es [, e1]
	const initEphemeralPublic = x25519.getPublicKey(initEphemeral);
	dialer.mixHash(initEphemeralPublic);
	dialer.mixKey(x25519.getSharedSecret(initEphemeral, respStaticPublic));
	const one: Uint8Array[] = [initEphemeralPublic];
	const kem = hybrid == null ? null : ml_kem1024.keygen(hybrid.initKemSeed);
	if (hybrid != null && kem != null) one.push(dialer.encryptAndHash(hybrid.forcedKemPublic ?? kem.publicKey));
	payloadTranscripts.push(dialer.h);
	one.push(dialer.encryptAndHash(payloads[0]));
	messages.push(concat(...one));

	answerer.mixHash(initEphemeralPublic);
	answerer.mixKey(x25519.getSharedSecret(respStatic, initEphemeralPublic));
	let at = 32;
	let kemPublicRead: Uint8Array | null = null;
	if (hybrid != null) {
		kemPublicRead = answerer.decryptAndHash(messages[0].slice(at, at + kemPublicBytes + 16));
		at += kemPublicBytes + 16;
	}
	expectEqual("message one transcript", hex(answerer.h), hex(payloadTranscripts[0]));
	expectEqual("message one payload", hex(answerer.decryptAndHash(messages[0].slice(at))), hex(payloads[0]));
	if (hybrid?.forcedKemPublic != null) return { messages, payloadTranscripts, handshakeHash: dialer.h };

	// <- e, ee [, ekem1]
	const respEphemeralPublic = x25519.getPublicKey(respEphemeral);
	answerer.mixHash(respEphemeralPublic);
	answerer.mixKey(x25519.getSharedSecret(respEphemeral, initEphemeralPublic));
	const two: Uint8Array[] = [respEphemeralPublic];
	if (hybrid != null && kemPublicRead != null) {
		const reply = ml_kem1024.encapsulate(kemPublicRead, hybrid.respKemSeed.slice(0, 32));
		two.push(answerer.encryptAndHash(reply.cipherText));
		answerer.mixKey(reply.sharedSecret);
	}
	payloadTranscripts.push(answerer.h);
	two.push(answerer.encryptAndHash(payloads[1]));
	messages.push(concat(...two));

	dialer.mixHash(respEphemeralPublic);
	dialer.mixKey(x25519.getSharedSecret(initEphemeral, respEphemeralPublic));
	at = 32;
	if (kem != null) {
		const replyRead = dialer.decryptAndHash(messages[1].slice(at, at + kemPublicBytes + 16));
		at += kemPublicBytes + 16;
		dialer.mixKey(ml_kem1024.decapsulate(replyRead, kem.secretKey));
	}
	expectEqual("message two transcript", hex(dialer.h), hex(payloadTranscripts[1]));
	expectEqual("message two payload", hex(dialer.decryptAndHash(messages[1].slice(at))), hex(payloads[1]));

	// -> s, se
	const initStaticPublic = x25519.getPublicKey(initStatic);
	const sealedStatic = dialer.encryptAndHash(initStaticPublic);
	dialer.mixKey(x25519.getSharedSecret(initStatic, respEphemeralPublic));
	payloadTranscripts.push(dialer.h);
	messages.push(concat(sealedStatic, dialer.encryptAndHash(payloads[2])));

	const staticRead = answerer.decryptAndHash(messages[2].slice(0, 48));
	expectEqual("message three static", hex(staticRead), hex(initStaticPublic));
	answerer.mixKey(x25519.getSharedSecret(respEphemeral, staticRead));
	expectEqual("message three transcript", hex(answerer.h), hex(payloadTranscripts[2]));
	expectEqual("message three payload", hex(answerer.decryptAndHash(messages[2].slice(48))), hex(payloads[2]));
	expectEqual("handshake hash agreement", hex(answerer.h), hex(dialer.h));

	// Transport: the dialer wrote last, so the answerer speaks next.
	const [dialerKey, answererKey] = dialer.split();
	const counters = { dialer: 0n, answerer: 0n };
	const empty = new Uint8Array(0);
	for (let i = 3; i < payloads.length; i += 1) {
		const fromAnswerer = i % 2 === 1;
		const key = fromAnswerer ? answererKey : dialerKey;
		const n = fromAnswerer ? counters.answerer++ : counters.dialer++;
		const sealed = seal(key, n, empty, payloads[i]);
		expectEqual(`transport message ${i}`, hex(open(key, n, empty, sealed)), hex(payloads[i]));
		messages.push(sealed);
	}
	return { messages, payloadTranscripts, handshakeHash: dialer.h };
}

/** The ML-KEM library reproduces an answer the Zig standard library also gives. */
function checkKemKnownAnswer(): void {
	const pair = ml_kem1024.keygen(counting(0x00, 64));
	const reply = ml_kem1024.encapsulate(pair.publicKey, counting(0x40, 32));
	expectEqual("ML-KEM public key", hex(pair.publicKey.slice(0, 8)), "4b94c29450111191");
	expectEqual("ML-KEM reply", hex(reply.cipherText.slice(0, 8)), "3ce00ba803c544b0");
	const shared = "0ad8d1ea1b8dd788979b4379581218df9321bdce5567eca42ae6be7d395f1a54";
	expectEqual("ML-KEM shared secret", hex(reply.sharedSecret), shared);
	expectEqual("ML-KEM decapsulation", hex(ml_kem1024.decapsulate(reply.cipherText, pair.secretKey)), shared);
}

function checkPublished(published: Published): Uint8Array[] {
	expectEqual("published protocol_name", published.protocol_name, xkName);
	const payloads = published.messages.map((message) => unhex(message.payload));
	const built = transcript(xkName, published, payloads, null);
	published.messages.forEach((message, i) => {
		expectEqual(`published message ${i}`, hex(built.messages[i]), message.ciphertext);
	});
	expectEqual("published handshake_hash", hex(built.handshakeHash), published.handshake_hash);
	return payloads;
}

function buildHybrid(published: Published, payloads: Uint8Array[]): HybridVector {
	const seeds = { initKemSeed: counting(0x00, 64), respKemSeed: counting(0x40, 64) };
	const built = transcript(hybridName, published, payloads, seeds);
	const overhead = 32 + kemPublicBytes + 16 + 16;
	for (const i of [0, 1]) {
		if (built.messages[i].length !== overhead + payloads[i].length) {
			throw new Mismatch(`hybrid message ${i} is ${built.messages[i].length} bytes`);
		}
	}
	const refused = transcript(hybridName, published, [new Uint8Array(0)], {
		...seeds,
		forcedKemPublic: new Uint8Array(kemPublicBytes).fill(0xff),
	});
	return {
		protocol_name: hybridName,
		init_prologue: published.init_prologue,
		init_static: published.init_static,
		init_ephemeral: published.init_ephemeral,
		init_remote_static: published.init_remote_static,
		init_kem_seed: hex(seeds.initKemSeed),
		resp_prologue: published.resp_prologue,
		resp_static: published.resp_static,
		resp_ephemeral: published.resp_ephemeral,
		resp_kem_seed: hex(seeds.respKemSeed),
		handshake_hash: hex(built.handshakeHash),
		messages: built.messages.map((ciphertext, i) => ({
			payload: hex(payloads[i]),
			ciphertext: hex(ciphertext),
			...(i < built.payloadTranscripts.length ? { transcript: hex(built.payloadTranscripts[i]) } : {}),
		})),
		noncanonical_message_one: hex(refused.messages[0]),
	};
}

/**
 * One answerer's hybrid identity proof (ADR-0082) over the hybrid vector's
 * second message. No published ML-DSA answer is checked here: the Zig tests
 * build the same proof with the Zig standard library, so two implementations
 * that share no code have to agree on every byte.
 */
function buildProof(transcript: string): Record<string, string> {
	const text = (value: string) => new TextEncoder().encode(value);
	const seed = counting(0x80, 32);
	const edPublic = ed25519.getPublicKey(seed);
	const xStatic = ed25519.utils.toMontgomery(edPublic);
	const mlDsaSeed = blake3(seed, { context: text("glowcap identity ml-dsa-87 v1") });
	const mlDsa = ml_dsa87.keygen(mlDsaSeed);
	const fingerprint = blake3(concat(edPublic, mlDsa.publicKey), { context: text("glowcap identity fingerprint v1") });
	const role = 1; // the answerer
	const statement = concat(
		text("glowcap sealed identity proof v2"),
		Uint8Array.of(role),
		unhex(transcript),
		edPublic,
		xStatic,
		fingerprint,
	);
	const rnd = counting(0xc0, 32);
	const edSignature = ed25519.sign(statement, seed);
	const mlDsaSignature = ml_dsa87.sign(statement, mlDsa.secretKey, { extraEntropy: rnd });
	if (
		!ed25519.verify(edSignature, statement, edPublic) ||
		!ml_dsa87.verify(mlDsaSignature, statement, mlDsa.publicKey)
	) {
		throw new Mismatch("proof vector does not verify under its own keys");
	}
	const proof = concat(edPublic, edSignature, mlDsa.publicKey, mlDsaSignature);
	if (statement.length !== 161 || proof.length !== 7315) {
		throw new Mismatch(`proof vector is ${statement.length} and ${proof.length} bytes`);
	}
	return {
		ed25519_seed: hex(seed),
		role: "responder",
		transcript,
		x25519_static: hex(xStatic),
		ml_dsa_seed: hex(mlDsaSeed),
		ml_dsa_rnd: hex(rnd),
		designator: hex(edPublic) + hex(fingerprint),
		statement: hex(statement),
		proof: hex(proof),
	};
}

/** Name the first top-level field, or message, where two vectors differ. */
function firstDifference(built: HybridVector, committed: Record<string, unknown>): string | null {
	for (const [field, value] of Object.entries(built)) {
		if (field === "messages") continue;
		if (committed[field] !== value) return field;
	}
	const messages = committed.messages;
	if (!Array.isArray(messages) || messages.length !== built.messages.length) return "messages";
	for (let i = 0; i < built.messages.length; i += 1) {
		const message: unknown = messages[i];
		if (JSON.stringify(message) !== JSON.stringify(built.messages[i])) return `messages[${i}]`;
	}
	const extra = Object.keys(committed).find((field) => !(field in built));
	return extra ?? null;
}

function main(args: string[]): number {
	const mode = args.length === 1 ? args[0] : "";
	if (mode !== "--check" && mode !== "--write") {
		console.error("usage: noise_vectors.ts --check | --write");
		return 2;
	}
	try {
		checkKemKnownAnswer();
		const published: Published = JSON.parse(Deno.readTextFileSync(publishedUrl));
		const built = buildHybrid(published, checkPublished(published));
		const proof = buildProof(built.messages[1].transcript ?? "");
		if (mode === "--write") {
			Deno.writeTextFileSync(hybridUrl, JSON.stringify(built, null, 2) + "\n");
			Deno.writeTextFileSync(proofUrl, JSON.stringify(proof, null, 2) + "\n");
			console.log(`wrote ${hybridUrl.pathname} and ${proofUrl.pathname}`);
			return 0;
		}
		const committed: Record<string, unknown> = JSON.parse(Deno.readTextFileSync(hybridUrl));
		const field = firstDifference(built, committed);
		if (field != null) {
			throw new Mismatch(`committed vector differs at ${field}; rerun with --write only if the suite changed`);
		}
		const committedProof: Record<string, unknown> = JSON.parse(Deno.readTextFileSync(proofUrl));
		const proofField = Object.keys({ ...committedProof, ...proof }).find((name) =>
			committedProof[name] !== proof[name]
		);
		if (proofField != null) {
			throw new Mismatch(
				`committed proof vector differs at ${proofField}; rerun with --write only if ADR-0082 changed`,
			);
		}
		console.log(`noise vectors: ${hybridName} and the hybrid identity proof reproduced from independent libraries`);
		return 0;
	} catch (err) {
		if (!(err instanceof Mismatch)) throw err;
		console.error(`noise_vectors: ${err.message}`);
		return 1;
	}
}

Deno.exit(main(Deno.args));
