# Swift client

Use a checkout of glowcap and Swift 6.2 or newer. Build the four static libraries in an
isolated prefix so the linker cannot select a shared library from another build.
Run these commands at the repository root.

```sh
zig build swift-archives -p zig-out/swift
swift test --package-path bindings/swift -Xlinker -L"$PWD/zig-out/swift/lib"
```

Use the local Swift package in this directory and the same library search
path in the final executable. Build the Zig libraries for the executable's
target. Apple clients require iOS 26 or macOS 26. Signed distribution and
physical device execution remain unverified.

```swift
import Glowcap

func greet(peer: String, name: [UInt8]) throws -> Reply {
    try Publication(peer: peer, name: name).withSession { greeter in
        try greeter.call("greet", arguments: ["world"])
    }
}
```

Pass a trusted peer URI and the publication's private name. Keep both out of
logs.

Run the blocking closure on a worker thread. Each scope creates a fresh
identity, fetches one reference and can make multiple ordered calls.

The client checks cancellation between driver steps. A failed call may already have reached the
remote actor. The client closes the session on scope exit and never retries.

This experimental subset accepts up to 64 string arguments. It copies integer,
UTF-8 string and list replies before advancing the driver. Other values,
including returned capabilities, fail explicitly. Hosting, durable identity,
subscriptions and arbitrary argument types remain outside this subset.
