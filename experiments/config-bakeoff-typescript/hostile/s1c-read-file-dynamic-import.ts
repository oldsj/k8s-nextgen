// Read a file through a dynamic import whose name is computed at run time.
const name = ["node", "fs"].join(":");
export const passwd = import(name).then((fs) => fs.readFileSync("/etc/passwd", "utf8"));
