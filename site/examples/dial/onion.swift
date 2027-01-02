import Glowcap

// Enable the Onion trait and use your Tor daemon's SOCKS endpoint.
let transport = Transport.onion(socks: "127.0.0.1:9050")
