// Production layer: every workload has at least 3 replicas.
// Free style: a loop over whatever the base declared.
import "./base";

const MIN_REPLICAS = 3;

for (const w of objects("Workload")) {
  if (w.fields.replicas < MIN_REPLICAS) {
    override(w, { replicas: MIN_REPLICAS });
  }
}
