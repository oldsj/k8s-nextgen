// A server as a Node service usually writes one: listen(port) with no host.
import http from "node:http";
http.createServer((_, res) => res.end("ok\n")).listen(Number(process.env.PORT || 8080), () => console.log("node-listen: listening"));
