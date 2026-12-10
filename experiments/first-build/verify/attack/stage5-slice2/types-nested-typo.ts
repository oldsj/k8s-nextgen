// A misspelled field inside a record of a list an override writes.
import { web } from "./ovr-base";
override(web, { ports: [{ port: 8081, protcol: "tcp" }] });
