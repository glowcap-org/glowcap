"""An HTTP server on 127.0.0.1 for checks that need a local mirror."""

import socketserver
from http.server import ThreadingHTTPServer


class LoopbackHTTPServer(ThreadingHTTPServer):
    """Serve `handler` on a free loopback port without asking who 127.0.0.1 is.

    `HTTPServer.server_bind` looks up the machine's name for the address it
    bound. On a Mac whose resolver is slow, that lookup alone can outlast a
    check's deadline, and no check reads the name.
    """

    def __init__(self, handler):
        super().__init__(("127.0.0.1", 0), handler)

    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = "127.0.0.1", self.server_address[1]
