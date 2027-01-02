# Swift binding

Use Swift 6.4.4 or newer to publish a named object or call one over TCP, iroh or onion.
The binding ships as a local Swift package in the glowcap checkout.

## Build and test

Run this command at the repository root with Cargo installed. The separate install directory
keeps the four static libraries apart from shared libraries for other clients.

```sh
zig build swift-test -p zig-out/swift
```

Swift and Zig take turns hosting a [counter](Tests/GlowcapTests/HostCounter.swift)
on loopback. Each [client](Tests/GlowcapTests/Counter.swift) makes two calls
to the same object on each TCP profile. Swift peers also exercise direct
iroh and the Zig loopback Tor fixture. These tests run without public discovery
or a live Tor network.
For the libraries alone, run `zig build swift-archives -p zig-out/swift`.
Build them for the target of the final executable and use headers from the same checkout.

## Call a publication

Add `bindings/swift` as a local package, select the `Glowcap` product and
add `zig-out/swift/lib` to the final executable's library search paths.
With SwiftPM, pass `-Xlinker -L"$PWD/zig-out/swift/lib"` from the checkout root.
On Linux the test step uses Swift's bundled LLD. Pass `-Xswiftc -use-ld=lld`
to use the same linker for your executable.
Apple targets require iOS 26 or macOS 26. Signed distribution and
physical device execution remain unverified.

```swift
import Glowcap

func greet(peer: String, name: [UInt8]) async throws -> Reply {
    try await Publication(peer: peer, name: name).withSession { call in
        try await call("greet", ["world"])
    }
}
```

Pass a trusted peer URI and the publication's private name. Keep both out of
logs.

Use `try await` from any actor, including the main actor. Each scope
creates a fresh identity and fetches one reference. The `call` closure
cannot escape its session. Pass `[]` for a method with no arguments.

You can suspend between calls and return owned replies. Use consecutive
awaits when order matters. Calls from `async let` children can arrive in
either order. The binding serializes calls and releases the driver before
`withSession` returns.

## Listen and publish

```swift
import Glowcap

func serve(name: [UInt8], ready: @Sendable (String) throws -> Void) async throws {
    let server = Server(name: name) { method, arguments in
        guard method == "greet", arguments.count == 1 else {
            throw CallError.invalidArgument
        }
        return "Hello, " + arguments[0]
    }
    try await server.serve(ready: ready)
}
```

The TCP server binds to `127.0.0.1:0` by default. Pass `at:` to choose a
different address. The `ready` closure receives the actual peer URI.
Share it with the caller and return. The driver cannot accept connections
while the closure is running.

Start a separate task for the caller.
Cancel the serving task to stop an idle listener.

One server publishes one object. Its handler runs serially on the thread
driving the server. Throwing breaks a call without sending the Swift error
text to the caller.

By default the server keeps listening after a clean close and throws on a
session failure. To choose when to stop, pass `continueAfterSession:`.
The closure receives each session's failure or
`nil` on clean close. Return `true` to keep serving or `false` to stop the
listener and close all remaining sessions.

## Choose a transport

Both initializers default to `transport: .noiseTCP`. Of the TCP profiles, only Noise
encrypts the stream and authenticates the peer. For isolated tests, select
`.clearTCP` or `.testingTCP` explicitly on both sides. Both carry cleartext
without peer authentication. Never send private names or data over them.
A mismatched URI is refused before dialing.

### Optional transports

Enable the matching trait in the SwiftPM dependency, for example
`.package(path: "bindings/swift", traits: ["Iroh", "Onion"])`.
Build the libraries you select in the same install directory.

| Trait | Command | Transport |
| --- | --- | --- |
| `Iroh` | `zig build swift-archives iroh-abi -p zig-out/swift` | `.iroh(.direct)` uses addresses in the URI. Select `.iroh(.discovery)` to opt into public discovery. |
| `Onion` | `zig build swift-onion-archives -p zig-out/swift` | `.onion(socks: "127.0.0.1:9050")` dials through your Tor daemon. |

Iroh needs Cargo at build time. Package its shared library with the application
and make it available to the loader. For a checkout test, pass
`-Xlinker -rpath -Xlinker "$PWD/zig-out/swift/lib"` to SwiftPM.

For an ephemeral onion service, use
`try Transport.onion(socks: socks, control: control, cookie: cookie)`.
Supply your daemon's endpoints and the 32 raw bytes from its authentication
cookie file. Keep that cookie private. Callers need only SOCKS access.
For both providers omit `at:` and share the full URI from `ready`.

## Failure and ownership

Cancelling a task wakes an idle driver. Both roles check cancellation
between driver steps. A failed call may
already have reached the remote actor. The client closes the session on
scope exit and never repeats a call.

The `.driver` case of [CallError](Sources/Glowcap/Driver.swift) carries
an owned [DriverFailure](Sources/Glowcap/DriverFailure.swift). It preserves
the primary cause, the first secondary cause, the total secondary count
and any carrier detail. Malformed diagnostics produce `.invalidDriverFailure`.

If both the operation and cleanup fail, `CleanupFailure` keeps both errors.
A refused terminal release keeps the C resources alive. The next driver
scope retries each pending release once before opening a connection and
throws if cleanup fails.

Calls take up to 64 string arguments. Swift handlers return strings. A
client copies integer, UTF-8 string and list replies before advancing the
driver. Other values, including returned capabilities, fail explicitly.
Durable identity, subscriptions and handoff remain outside this API.
