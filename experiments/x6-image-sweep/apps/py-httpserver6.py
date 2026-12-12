# The change for py-httpserver.py: an IPv6 socket on "::", which also takes IPv4 (dual stack).
import http.server, os, socket


class Server(http.server.ThreadingHTTPServer):
    address_family = socket.AF_INET6

    def server_bind(self):
        self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        super().server_bind()


port = int(os.environ.get("PORT", "8080"))
print("py-httpserver6: listening", flush=True)
Server(("::", port), http.server.SimpleHTTPRequestHandler).serve_forever()
