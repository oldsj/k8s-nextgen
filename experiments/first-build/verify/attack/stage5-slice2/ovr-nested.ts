// A list of records replaced whole by a layer; the server refuses its second record's port.
import { web } from "./ovr-base";
override(web, { ports: [{ port: 8081 }, { port: 0 }] });
