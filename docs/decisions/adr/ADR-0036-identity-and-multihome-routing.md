---
id: ADR-0036
status: accepted
date: 2026-10-19
tags: ["handoff", "locator", "transport", "browser", "locators", "netlayer", "negotiation", "glowcap-next"]
decision: "The private identity-route form names a durable public key in an id locator."
supersedes: []
superseded_by: []
amends: []
amended_by: []
---

# ADR-0036 Identity and multihome routing

## Context

A list of addresses does not establish that those addresses reach the same capability peer. Reachability policy must retain a specific identity requirement.

## Decision

Ordered via routes must prove the key the id locator names. The Node admits a bounded race of two strong routes and replenishes that window in source order.

The first completed route with the required proof wins. The driver loop races transport connects and gives one ready carrier the CapTP handshake. Sending two authenticated hellos would let the receiving Host interpret the second as a reconnect and close the first session.

While the handshake slot is occupied, the provider keeps a standby connect request until the driver can claim its result or cancel it. A failed result can delay replenishing the route window until admission resumes. This keeps the provider responsible for the connection until the driver is ready to service it.

A ready standby gets its own handshake window if it takes over. When the lead handshake times out with a sibling route still in flight, the driver stops writing to the lead wire and gives its carrier the existing close window. At the close deadline, a provider that cannot abort keeps the detached carrier for cleanup while the next route proceeds. A timeout without a sibling reports immediately.

Only after strong routes fail can handoff-scoped alt-locators be tried serially in their declared order. Weak advice cannot outrank strong identity proof.

The negotiated private feature admits this vocabulary. Baseline handoff lowers to a compatible route without changing its canonical record arity. Generic physical dial planning does not interpret an identity bundle as a transport.

## Alternatives and consequences

An address list without a common authenticated identity cannot safely support a transport-independent sturdyref. Adding an identity field would recreate the chosen form less directly. An inert comparison vocabulary would add a branch without a usable contract.

The library assigns no hidden transport preference. Publishers order their routes, and receiver policy does not rewrite the signed ranking. Listener discovery remains application policy. These names are a glowcap-private extension, not an upstream OCapN claim.

The handshake slot orders writes in the driver. A peer can still process bytes already delivered by a retired carrier after fallback starts.

## Evidence

Route bounds, proof requirements, cancellation, cache selection and baseline lowering run under `zig build test`. The [conformance manifest](../../ocapn-conformance.md) states the private-profile boundary.
