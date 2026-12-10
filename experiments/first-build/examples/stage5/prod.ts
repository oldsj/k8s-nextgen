// A layer on demo.ts: production gives web more memory and a quieter log.
// The base is not edited.
import { web } from "./demo";

override(web, {
  memory: "512Mi",
  env: { ...web.fields.env, LOG_LEVEL: "warn" },
});
