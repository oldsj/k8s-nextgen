// Production layer: every workload has at least 3 replicas.
// Plain style: one override per workload, nothing else. The base is not edited.
import { api, ledger } from "./base";

override(ledger, { replicas: Math.max(ledger.fields.replicas, 3) });
override(api, { replicas: Math.max(api.fields.replicas, 3) });
