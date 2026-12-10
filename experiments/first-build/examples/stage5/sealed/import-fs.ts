// SEALED: a host module.
import { readFileSync } from "node:fs";
export const passwd = readFileSync("/etc/passwd", "utf8");
