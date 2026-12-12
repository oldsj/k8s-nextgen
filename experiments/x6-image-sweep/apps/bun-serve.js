// A server as a Bun service usually writes one: Bun.serve with a port and no hostname.
Bun.serve({ port: Number(process.env.PORT || 8080), fetch: () => new Response("ok\n") });
console.log("bun-serve: listening");
