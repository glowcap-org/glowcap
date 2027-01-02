import Glowcap

// Enable the Onion trait. Read the cookie from your Tor daemon's cookie file.
func onionListener(cookie: [UInt8]) throws -> Transport {
    try .onion(socks: "127.0.0.1:9050", control: "127.0.0.1:9051", cookie: cookie)
}
