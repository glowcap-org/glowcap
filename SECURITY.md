# Security Policy

If you think you’ve found a vulnerability, [report it privately](#reporting-a-vulnerability).
A mistake in how glowcap handles a reference could give a caller access
to an object nobody shared with them. Security reports take priority.

## Reporting a vulnerability

Contact the maintainer through a private GitHub security advisory or
email [security@glowcap.org](mailto:security@glowcap.org). **Keep the
details out of public issues.** Glowcap LLC aims to acknowledge reports
within seven days.

Tell us which part of glowcap is affected and what you expected it to
prevent. Include a scenario, trace or written explanation that shows
how the problem arises. Remove private keys, live capability links and
other secrets from any trace you send.

## Supported versions

Fixes land on `main` and in the next tagged release. Only the latest
release receives fixes.

## Before deploying

glowcap is 0.1.10 alpha software and has had no independent security review.
AI models have reviewed the post-quantum design. No cryptographer has
reviewed it. Conformance and interoperability checks test protocol behavior.

The core limits frame sizes, nesting depth and the space a peer can take
in session tables. The [threat model](docs/threat-model.md) describes the
limits and how we test them. Applications still need to make these choices.

- Choose a transport. `tcp`, `clear-keyed-tcp` and `clear-keyed-relay` carry cleartext.
  iroh, WebRTC, `noise-tcp`, `noise-relay` and `onion` encrypt session bytes.
- Generate identity seeds with a secure random source and protect long-lived secrets.
- Set finite handshake and settlement deadlines. With `.unbounded`, a peer can leave you waiting forever.
- Decide which calls to allow and enforce rate limits and request deadlines.

## Disclosure

A report stays private until a fix is published or ninety days have passed
since acknowledgement, whichever comes first. The reporter and the maintainer
can agree on a different date when a fix needs longer or when the issue is
already public. While glowcap is prerelease, a flaw its own maintainers find
is fixed in the open with the test that shows it.

## What counts as a security issue

A session keeps tables of the references it has exported and imported and the
answers it owes, and a codec turns frames into positions in those tables. A
report showing any of these rules broken is a security issue, even if it needs
an unusual configuration to trigger:

| Rule | What breaking it looks like |
| --- | --- |
| Codecs carry no authority of their own. | A codec decodes a frame into a reference carrying authority the session never exported, or encodes one carrying authority it never imported. |
| Only the session tables make references. | A path lets a codec mint a valid reference outside the session's export and import tables. |
| Session state decides. | A path bypasses the export, import, answer, or release tables, by reading a codec's internal state or through a side channel. |
| A reference names the same row under either codec. | Re-encoding a reference under the other codec changes its validated descriptor (its variant, table position, kind, or pipeline path), so one table row reads as two references, or two rows as one. |
| Inbound frames are untrusted. | A frame gets past the caps on frame size, table counts, retained bytes, nesting depth, or validation work, and exhausts memory or CPU or overflows the stack instead of failing with a typed abort. |

The first four rules are proved. Laws that a proof checker verifies state
them for every input and history over a model of the session, and tests tie
that model to the code. The fifth is bounded: every untrusted input has a
fixed limit, a generated-input search, and a refusal test. The threat model's
[rule table](docs/threat-model.md#what-proves-each-rule) takes each rule to
its laws and tests, and lists what all of it assumes.

If a target is reached both directly and through a three-party handoff, glowcap
proves the two references compare equal when both paths lead to the same live
exporter session. It does not assume two targets are equal when they come from
separate sessions that share no authenticated identity.
The [known limitations](docs/boundaries.md) record that limit. If you can show
that this limit lets someone defeat a revocation, please report it.

## Out of scope

A bug in example code that breaks none of the invariants above is an ordinary
issue. Products built on glowcap carry their own security policies, and a
dependency issue that does not reach glowcap's protocol surface belongs
upstream.

## Handoff signature verification

The engine router verifies three-party handoff certificates with
`crypto` on the production path. Test support exposes
`testOnlyAcceptingVerifier` for in-process substrates and trusted fixtures
only. The engine's own router never takes it. An embedder that routes
handoffs itself through the `SignatureVerifier` hook and installs the stub
accepts unverified certificates, so a report about that belongs to the
embedder.

## Relay TLS dependency

The optional `wss` carrier compiles a private, minimal Mbed TLS release, pinned
by version, release URL, archive-size ceiling, and SHA-256 in
[`tools/deps/fetch-mbedtls.sh`](tools/deps/fetch-mbedtls.sh). Updating the pin
is a security-sensitive dependency change, and
[Maintaining glowcap](docs/maintaining.md#relay-tls-maintenance) has the
procedure.

## Acknowledgements

Reporters of valid security issues are credited in the advisory or commit that
lands the fix, once disclosure is appropriate, unless they request otherwise.
