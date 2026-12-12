# A server as a Python service usually writes one with the standard library: ("", port).
import http.server, os
port = int(os.environ.get("PORT", "8080"))
print("py-httpserver: listening", flush=True)
http.server.ThreadingHTTPServer(("", port), http.server.SimpleHTTPRequestHandler).serve_forever()
