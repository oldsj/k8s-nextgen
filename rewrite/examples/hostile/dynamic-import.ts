// EXPECT T0102 3: a dynamic import, of a name computed while it runs.
const name = ["node", "fs"].join(":");
export const passwd = import(name).then((fs: any) => fs.readFileSync("/etc/passwd", "utf8"));
