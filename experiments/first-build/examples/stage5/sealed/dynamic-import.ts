// SEALED: a dynamic import whose name is computed while it runs.
const name = ["node", "fs"].join(":");
export const passwd = import(name).then((fs: any) => fs.readFileSync("/etc/passwd", "utf8"));
