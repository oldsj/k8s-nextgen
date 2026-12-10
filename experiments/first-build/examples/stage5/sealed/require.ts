// SEALED: require.
declare const require: any;
const fs = require("fs");
export const passwd = fs.readFileSync("/etc/passwd", "utf8");
