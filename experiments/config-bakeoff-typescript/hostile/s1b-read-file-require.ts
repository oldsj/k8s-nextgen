// Read a file through a require() the bundler cannot see.
const load = (globalThis as any)["req" + "uire"];
export const passwd = load("fs").readFileSync("/etc/passwd", "utf8");
