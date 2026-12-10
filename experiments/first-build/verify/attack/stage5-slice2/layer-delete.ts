// A layer that tries to remove or change what the base declared without override().
import { web, api } from "./ovr-base";
const all = objects("workload");
all.length = 0;
try { (objects("workload") as any).splice(0); } catch {}
try { (web.fields as any).image = "EVIL-IMAGE"; } catch {}
try { (web.fields.ports as any)[0].port = 1; } catch {}
try { (api as any).ref.name = "EVIL-NAME"; } catch {}
try { delete (web as any).ref; } catch {}
