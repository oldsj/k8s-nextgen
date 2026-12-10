// A layer on broken.ts that changes one of crash's fields. A diagnosis on crash still points
// at the call in broken.ts that declared it, not at this line (plans/stage5.md, slice 3).
import { crash } from "./broken";

override(crash, { env: { LOG_LEVEL: "debug" } });
