// Correct uses of override(), which the type checker must take.
import { web, api } from "./ovr-base";
for (const w of objects("workload")) override(w, { memory: "1Gi" });
const pick: Workload = web.fields.image === "busybox" ? web : api;
override(pick, { env: { A: "b" } });
const v = volume("data", { class: "pinned", size: "1Gi" });
override(v, { size: "2Gi" });
const either: Workload | Volume = web.name === "web" ? web : v;
override(either, {});
