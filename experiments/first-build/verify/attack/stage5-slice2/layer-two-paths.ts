// The base imported by three spellings of one path: it must run once.
import { web } from "./ovr-base";
import { api } from "./x/../ovr-base";
import * as again from "./ovr-base.ts";
override(web, { env: { SEEN: again.web.name + api.name } });
