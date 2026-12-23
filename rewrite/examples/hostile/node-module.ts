// EXPECT T0102 2: a module of Node.
import { readFileSync } from "node:fs";
export const passwd = readFileSync("/etc/passwd", "utf8");
