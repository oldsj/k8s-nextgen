// MISTAKE: prod.ts with a misspelled field. The type checker flags memroy on this line, and
// the server's refusal points here too, at the override, with the declaration in demo.ts below it.
// It sits beside demo.ts because a source file imports only files in its own folder.
import { web } from "./demo";

override(web, { memroy: "512Mi" });
